import SwiftUI
import Foundation
import Combine
import Darwin
import AudioToolbox

/// The App Group the app and the plugin share.
nonisolated enum KleinGroup {
    static let id = "group.com.fluxgeist.kleinbottle"
    static var container: URL? { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) }

    /// Link the plugin uses to bring the app forward:
    /// kleinbottle://effect?loop=0&id=<uuid>  (open that effect's window)
    /// kleinbottle://add?loop=0               (open the effect picker for that loop)
    static let urlScheme = "kleinbottle"
}

// MARK: - The app's effect list, shown in the plugin

nonisolated struct ChainListing: Codable, Equatable {
    nonisolated struct Entry: Codable, Equatable, Identifiable {
        var id: UUID
        var name: String
        var bypassed: Bool
    }
    var loops: [[Entry]] = [[], [], []]

    private static var fileURL: URL? { KleinGroup.container?.appendingPathComponent("chains.json") }

    func write() {
        guard let url = Self.fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func read() -> ChainListing? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ChainListing.self, from: data)
    }
}

// MARK: - Shared memory between the app and the plugin

/// A small file in the App Group, mapped into both processes. It holds:
/// - a header (heartbeats, ring positions, flags),
/// - the knob values both sides keep in sync,
/// - two ring buffers: AUM's audio going to the app, and the processed audio coming back.
/// Each ring has exactly one writer and one reader, so no locks are needed.
nonisolated final class BridgeMemory: @unchecked Sendable {
    static let shared: BridgeMemory? = BridgeMemory()

    static let frames = 16384                 // ring size per direction (stereo frames)
    private static let mask = Int64(frames - 1)
    private static let magic: Int64 = 0x4B4C_4232   // "KLB2": return ring has the loop stems too
    /// Channels coming back from the app: main L/R, then loop A, B, C (L/R each).
    static let backChannels = 8

    // Header slots (Int64 each)
    private enum H {
        static let magic = 0
        static let toAppW = 1, toAppR = 2, fromAppW = 3, fromAppR = 4
        static let pluginBeat = 5, appBeat = 6
        static let pluginWants = 7, appServing = 8
        static let level = 9                  // frames waiting on the plugin side (≈ bridge delay)
        static let paramSeq = 10, pingSeq = 11, resetSeq = 12
        static let pluginRate = 13, appRate = 14
        // AUM's transport, published by the plugin every cycle (Doubles stored as bit patterns)
        static let tTempo = 15, tBeat = 16, tSigNum = 17, tSigDen = 18, tDownbeat = 19
        static let tFlags = 20, tSample = 21, tCycleStart = 22, tCycleEnd = 23
        static let tRefIndex = 24      // toAppW position the beat values belong to
        static let tValid = 25
        static let last = 25
    }

    private let h: UnsafeMutablePointer<Int64>
    private let paramStore: UnsafeMutablePointer<Float>
    private let meterStore: UnsafeMutablePointer<Float>
    private let toApp: UnsafeMutablePointer<Float>
    private let fromApp: UnsafeMutablePointer<Float>
    private let ticksPerSecond: Double

    private init?() {
        guard let url = KleinGroup.container?.appendingPathComponent("bridge.shm") else { return nil }
        let size = 4096 + Self.frames * (2 + Self.backChannels) * MemoryLayout<Float>.size
        let fd = open(url.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return nil }
        guard ftruncate(fd, off_t(size)) == 0 else { close(fd); return nil }
        let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        close(fd)
        guard let p, p != UnsafeMutableRawPointer(bitPattern: -1) else { return nil }

        h = p.assumingMemoryBound(to: Int64.self)
        paramStore = (p + 1024).assumingMemoryBound(to: Float.self)
        meterStore = (p + 1536).assumingMemoryBound(to: Float.self)
        toApp = (p + 4096).assumingMemoryBound(to: Float.self)
        fromApp = (p + 4096 + Self.frames * 2 * MemoryLayout<Float>.size).assumingMemoryBound(to: Float.self)

        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksPerSecond = 1e9 * Double(tb.denom) / Double(tb.numer)

        if h[H.magic] != Self.magic {
            for i in 1...H.last { h[i] = 0 }
            h[H.magic] = Self.magic
        }
    }

    private func now() -> Int64 { Int64(bitPattern: mach_absolute_time()) }

    private func fresh(_ slot: Int, within seconds: Double) -> Bool {
        let t = h[slot]
        return t != 0 && Double(now() - t) / ticksPerSecond < seconds
    }

    // MARK: Status (main thread)

    var appAlive: Bool { fresh(H.appBeat, within: 0.5) }
    var pluginAlive: Bool { fresh(H.pluginBeat, within: 0.5) }
    var appServing: Bool { appAlive && h[H.appServing] == 1 }
    var pluginWants: Bool { h[H.pluginWants] == 1 }
    var levelFrames: Int { Int(h[H.level]) }
    var pluginRate: Double { Double(h[H.pluginRate]) }
    var appRate: Double { Double(h[H.appRate]) }
    func setRate(_ rate: Double, plugin: Bool) { h[plugin ? H.pluginRate : H.appRate] = Int64(rate) }

    // MARK: Plugin side (AUM's audio thread)

    /// Sends this buffer of AUM audio to the app and fills `outL/outR` with processed audio
    /// coming back. Returns false when the app isn't serving; the plugin then processes itself.
    func pluginExchange(inL: UnsafeMutablePointer<Float>, inR: UnsafeMutablePointer<Float>,
                        outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>,
                        stemL: [UnsafeMutablePointer<Float>], stemR: [UnsafeMutablePointer<Float>],
                        frames n: Int, wants: Bool) -> Bool {
        h[H.pluginBeat] = now()
        h[H.pluginWants] = wants ? 1 : 0
        guard wants, appServing else { return false }

        // AUM audio -> app
        let w = h[H.toAppW]
        for f in 0..<n {
            let i = Int((w + Int64(f)) & Self.mask) * 2
            toApp[i] = inL[f]
            toApp[i + 1] = inR[f]
        }
        OSMemoryBarrier()
        h[H.toAppW] = w + Int64(n)

        // processed audio <- app
        let wr = h[H.fromAppW]
        OSMemoryBarrier()
        var r = h[H.fromAppR]
        var avail = wr - r
        if avail < 0 || avail > Int64(Self.frames) { r = wr; avail = 0 }
        if avail > Int64(n) * 4 + 2048 {           // too much backlog: drop some to keep the delay low
            r = wr - Int64(n) * 2
            avail = Int64(n) * 2
        }
        if avail >= Int64(n) {
            let ch = Self.backChannels
            for f in 0..<n {
                let i = Int((r + Int64(f)) & Self.mask) * ch
                outL[f] = fromApp[i]
                outR[f] = fromApp[i + 1]
                stemL[0][f] = fromApp[i + 2]; stemR[0][f] = fromApp[i + 3]
                stemL[1][f] = fromApp[i + 4]; stemR[1][f] = fromApp[i + 5]
                stemL[2][f] = fromApp[i + 6]; stemR[2][f] = fromApp[i + 7]
            }
            r += Int64(n)
        } else {                                    // the app hasn't caught up yet
            outL.update(repeating: 0, count: n)
            outR.update(repeating: 0, count: n)
            for k in 0..<3 {
                stemL[k].update(repeating: 0, count: n)
                stemR[k].update(repeating: 0, count: n)
            }
        }
        h[H.fromAppR] = r
        h[H.level] = wr - r
        return true
    }

    // MARK: App side (the app's audio thread)

    /// Replaces the app's input with AUM's audio when the plugin wants the bridge.
    /// Returns true while bridging; the app must then hand its output back with `appGiveOutput`.
    func appTakeInput(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>, frames n: Int) -> Bool {
        h[H.appBeat] = now()
        let serving = pluginAlive && h[H.pluginWants] == 1
        h[H.appServing] = serving ? 1 : 0
        guard serving else { return false }

        let w = h[H.toAppW]
        OSMemoryBarrier()
        var rd = h[H.toAppR]
        var avail = w - rd
        if avail < 0 || avail > Int64(Self.frames) { rd = w; avail = 0 }
        if avail > Int64(n) * 4 + 2048 {           // fell behind: catch up
            rd = w - Int64(n)
            avail = Int64(n)
        }
        appReadStart = rd
        if avail >= Int64(n) {
            for f in 0..<n {
                let i = Int((rd + Int64(f)) & Self.mask) * 2
                l[f] = toApp[i]
                r[f] = toApp[i + 1]
            }
            rd += Int64(n)
        } else {
            l.update(repeating: 0, count: n)
            r.update(repeating: 0, count: n)
        }
        h[H.toAppR] = rd
        return true
    }

    func appGiveOutput(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>,
                       stemL: [UnsafeMutablePointer<Float>], stemR: [UnsafeMutablePointer<Float>], frames n: Int) {
        let w = h[H.fromAppW]
        let ch = Self.backChannels
        for f in 0..<n {
            let i = Int((w + Int64(f)) & Self.mask) * ch
            fromApp[i] = l[f]
            fromApp[i + 1] = r[f]
            fromApp[i + 2] = stemL[0][f]; fromApp[i + 3] = stemR[0][f]
            fromApp[i + 4] = stemL[1][f]; fromApp[i + 5] = stemR[1][f]
            fromApp[i + 6] = stemL[2][f]; fromApp[i + 7] = stemR[2][f]
        }
        OSMemoryBarrier()
        h[H.fromAppW] = w + Int64(n)
    }

    // MARK: Transport (AUM's tempo, beat and play state)

    private func setD(_ slot: Int, _ v: Double) { h[slot] = Int64(bitPattern: v.bitPattern) }
    private func getD(_ slot: Int) -> Double { Double(bitPattern: UInt64(bitPattern: h[slot])) }

    /// Plugin, audio thread, before `pluginExchange`: what AUM's transport says right now.
    func publishTransport(valid: Bool, tempo: Double, sigNum: Double, sigDen: Int, beat: Double,
                          downbeat: Double, flags: UInt, samplePosition: Double,
                          cycleStart: Double, cycleEnd: Double) {
        setD(H.tTempo, tempo)
        setD(H.tBeat, beat)
        setD(H.tSigNum, sigNum)
        h[H.tSigDen] = Int64(sigDen)
        setD(H.tDownbeat, downbeat)
        h[H.tFlags] = Int64(bitPattern: UInt64(flags))
        setD(H.tSample, samplePosition)
        setD(H.tCycleStart, cycleStart)
        setD(H.tCycleEnd, cycleEnd)
        OSMemoryBarrier()
        h[H.tRefIndex] = h[H.toAppW]   // these values describe the audio written next
        h[H.tValid] = valid ? 1 : 0
    }

    /// App, audio thread: where the audio being processed this cycle started in the ring.
    private(set) var appReadStart: Int64 = 0

    /// App, audio thread: AUM's transport, moved to the audio the app is processing now
    /// and pushed ahead by the bridge delay, so the result lines up in AUM.
    func transportForApp(sampleRate sr: Double) -> AppTransport? {
        guard h[H.tValid] == 1 else { return nil }
        let tempo = getD(H.tTempo)
        guard tempo > 0, sr > 0 else { return nil }
        let flags = UInt(UInt64(bitPattern: h[H.tFlags]))
        let moving = flags & 2 != 0          // AUHostTransportStateFlags.moving
        let frameShift = Double(appReadStart - h[H.tRefIndex]) + Double(h[H.level])
        let beatShift = moving ? frameShift / sr * tempo / 60 : 0
        return AppTransport(
            tempo: tempo,
            sigNum: getD(H.tSigNum),
            sigDen: Int(h[H.tSigDen]),
            beat: getD(H.tBeat) + beatShift,
            downbeat: getD(H.tDownbeat),
            flags: flags,
            samplePosition: getD(H.tSample) + (moving ? frameShift : 0),
            cycleStart: getD(H.tCycleStart),
            cycleEnd: getD(H.tCycleEnd))
    }

    var transportText: String? {
        guard h[H.tValid] == 1 else { return nil }
        let flags = UInt(UInt64(bitPattern: h[H.tFlags]))
        return String(format: "AUM %.1f BPM · %@", getD(H.tTempo), flags & 2 != 0 ? "playing" : "stopped")
    }

    // MARK: Meters (app -> plugin while bridged)

    func publishMeters(_ m: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count { meterStore[i] = m[i] }
    }

    func meter(_ i: Int) -> Float { meterStore[i] }

    // MARK: Knob sync (main thread, both sides)

    var paramSeq: Int64 { h[H.paramSeq] }
    var pingSeq: Int64 { h[H.pingSeq] }
    var resetSeq: Int64 { h[H.resetSeq] }

    /// Publishes one knob change. Returns the new sequence number.
    func push(_ i: Int, _ v: Float) -> Int64 {
        paramStore[i] = v
        OSMemoryBarrier()
        let s = h[H.paramSeq] + 1
        h[H.paramSeq] = s
        return s
    }

    func pushAll(_ values: [Float]) -> Int64 {
        for i in P.persistent where i < values.count { paramStore[i] = values[i] }
        OSMemoryBarrier()
        let s = h[H.paramSeq] + 1
        h[H.paramSeq] = s
        return s
    }

    func sharedValue(_ i: Int) -> Float { paramStore[i] }

    func bumpPing() -> Int64 { let s = h[H.pingSeq] + 1; h[H.pingSeq] = s; return s }
    func bumpReset() -> Int64 { let s = h[H.resetSeq] + 1; h[H.resetSeq] = s; return s }
}

/// Keeps a side's knobs in step with the other side through the shared memory.
/// `apply` sets a value locally *without* publishing it again.
@MainActor
final class KnobSync {
    private let mem: BridgeMemory?
    private var lastParam: Int64 = 0
    private var lastPing: Int64 = 0
    private var lastReset: Int64 = 0

    init() {
        mem = BridgeMemory.shared
        lastPing = mem?.pingSeq ?? 0
        lastReset = mem?.resetSeq ?? 0
    }

    /// On startup: take over the other side's knobs if it's running, otherwise publish ours.
    func start(values: [Float], otherAlive: Bool, apply: (Int, Float) -> Void) {
        guard let mem else { return }
        if otherAlive && mem.paramSeq > 0 {
            lastParam = -1
            poll(values: values, apply: apply, ping: {}, reset: {})
        } else {
            lastParam = mem.pushAll(values)
        }
    }

    func publish(_ i: Int, _ v: Float) {
        guard let mem, i < P.count, i != P.ping, i != P.reset else { return }
        lastParam = mem.push(i, v)
    }

    func publishPing() { if let mem { lastPing = mem.bumpPing() } }
    func publishReset() { if let mem { lastReset = mem.bumpReset() } }

    /// Call a few times a second.
    func poll(values: [Float], apply: (Int, Float) -> Void, ping: () -> Void, reset: () -> Void) {
        guard let mem else { return }
        let seq = mem.paramSeq
        if seq != lastParam {
            lastParam = seq
            for i in P.persistent where i < values.count {
                let v = mem.sharedValue(i)
                if v != values[i] { apply(i, v) }
            }
        }
        if mem.pingSeq != lastPing { lastPing = mem.pingSeq; ping() }
        if mem.resetSeq != lastReset { lastReset = mem.resetSeq; reset() }
    }
}

// MARK: - Status badge

@MainActor
final class BridgeStatus: ObservableObject {
    enum Tone { case good, waiting, idle, bad }
    @Published var text = "…"
    @Published var tone: Tone = .idle
    private let isPlugin: Bool
    private var timer: AnyCancellable?
    /// Plugin only: whether the user wants processing done in the app.
    var pluginWantsApp: () -> Bool = { true }

    init(role: String) {
        isPlugin = role == "plugin"
        update()
        timer = Timer.publish(every: 0.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.update() }
    }

    private func update() {
        guard let mem = BridgeMemory.shared else {
            tone = .bad; text = "App Group not available"
            return
        }
        let rateNote: String = {
            let a = mem.appRate, p = mem.pluginRate
            return (a > 0 && p > 0 && a != p) ? " · sample rates differ (\(Int(a)) vs \(Int(p)))" : ""
        }()
        if isPlugin {
            if !pluginWantsApp() {
                tone = .idle; text = "Using the plugin's own engine (Send/Return)"
            } else if mem.appServing {
                let ms = mem.pluginRate > 0 ? Double(mem.levelFrames) / mem.pluginRate * 1000 : 0
                tone = .good; text = String(format: "Processing in the app · bridge ≈ %.0f ms", ms) + rateNote
                if let t = mem.transportText { text += " · " + t }
            } else {
                tone = .waiting; text = "Open the Flux Plasma app to process there (using Send/Return meanwhile)"
            }
        } else {
            if mem.appServing {
                tone = .good; text = "Serving AUM: input comes from the plugin, output goes back to AUM" + rateNote
                if let t = mem.transportText { text += " · " + t }
            } else if mem.pluginAlive {
                tone = .idle; text = "Plugin is open in AUM (not bridged)"
            } else {
                tone = .idle; text = "Standalone"
            }
        }
    }
}

struct BridgeBadge: View {
    @ObservedObject var status: BridgeStatus

    private var color: Color {
        switch status.tone {
        case .good: return .green
        case .waiting: return .orange
        case .idle: return .gray
        case .bad: return .red
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(status.text)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }
}

// MARK: - Transport handed to the effects the app hosts

nonisolated struct AppTransport {
    var tempo: Double
    var sigNum: Double
    var sigDen: Int
    var beat: Double
    var downbeat: Double
    var flags: UInt
    var samplePosition: Double
    var cycleStart: Double
    var cycleEnd: Double
}

/// What the app's hosted effects see as "the host's" tempo and transport.
/// While bridged it follows AUM; standalone it runs a steady 120 BPM, stopped.
nonisolated final class HostTransport: @unchecked Sendable {
    var sampleRate: Double = 48000
    var bridge: BridgeMemory?
    /// Set by the app's audio thread every cycle.
    var bridged = false
    private var ownSamples: Double = 0
    private var lastMoving = false

    /// App audio thread, end of every cycle.
    func advance(frames n: Int) { ownSamples += Double(n) }

    private func current() -> AppTransport {
        if bridged, let t = bridge?.transportForApp(sampleRate: sampleRate) { return t }
        let tempo = 120.0
        return AppTransport(tempo: tempo, sigNum: 4, sigDen: 4,
                            beat: ownSamples / sampleRate * tempo / 60, downbeat: 0,
                            flags: 0, samplePosition: ownSamples, cycleStart: 0, cycleEnd: 0)
    }

    func musicalContextBlock() -> AUHostMusicalContextBlock {
        return { [self] tempo, sigNum, sigDen, beat, offsetToNextBeat, downbeat in
            let t = current()
            tempo?.pointee = t.tempo
            sigNum?.pointee = t.sigNum
            sigDen?.pointee = t.sigDen
            beat?.pointee = t.beat
            if let offsetToNextBeat {
                let frac = t.beat - t.beat.rounded(.down)
                offsetToNextBeat.pointee = Int((1 - frac) * 60 / t.tempo * sampleRate)
            }
            if let downbeat {
                let beatsPerBar = t.sigNum * 4 / Double(max(t.sigDen, 1))
                if beatsPerBar > 0 {
                    let bars = ((t.beat - t.downbeat) / beatsPerBar).rounded(.down)
                    downbeat.pointee = t.downbeat + bars * beatsPerBar
                } else {
                    downbeat.pointee = t.downbeat
                }
            }
            return true
        }
    }

    func transportStateBlock() -> AUHostTransportStateBlock {
        return { [self] flags, samplePosition, cycleStart, cycleEnd in
            let t = current()
            var raw = t.flags & ~UInt(1)               // drop AUM's "changed" bit…
            let moving = raw & 2 != 0
            if moving != lastMoving { raw |= 1 }       // …and set it when play/stop actually changes
            lastMoving = moving
            flags?.pointee = AUHostTransportStateFlags(rawValue: raw)
            samplePosition?.pointee = t.samplePosition
            cycleStart?.pointee = t.cycleStart
            cycleEnd?.pointee = t.cycleEnd
            return true
        }
    }
}

import Foundation
import AVFoundation
import AudioToolbox
import os

// MARK: - Parameter layout (shared by the UI and the audio thread)

nonisolated enum P {
    static let perLoop = 9
    // per-loop parameter offsets
    static let pre = 0, hpf = 1, lpf = 2, slope = 3, mix = 4, invert = 5, on = 6, makeup = 7, phase = 8
    static func loop(_ i: Int, _ k: Int) -> Int { i * perLoop + k }
    /// Feedback from loop `from` into loop `to`. from == to is self-feedback (a bonus the pedal doesn't have).
    static func fb(_ from: Int, _ to: Int) -> Int { 27 + from * 3 + to }
    static let dry = 36, master = 37, trails = 38, safety = 39
    static let ping = 40, reset = 41   // counters: the UI bumps them, the DSP reacts
    /// Circular interface: WET = overall level of the loops, padX/padY = the mix pad's puck (0...1, 0.5 = centre).
    /// The pad replaces the per-loop MIX knobs (P.mix is kept only so old presets still load).
    static let wet = 42, padX = 43, padY = 44
    static let count = 45
    /// Everything that is a setting (saved, synced, exposed to AUM). Excludes the ping/reset counters.
    static let persistent: [Int] = Array(0..<40) + [wet, padX, padY]

    static let defaults: [Float] = {
        var d = [Float](repeating: 0, count: count)
        for i in 0..<3 {
            d[loop(i, pre)] = 0.7071
            d[loop(i, hpf)] = 0
            d[loop(i, lpf)] = 1
            d[loop(i, slope)] = 0
            d[loop(i, mix)] = 0.7071
            d[loop(i, invert)] = 0
            d[loop(i, on)] = 1
            d[loop(i, makeup)] = 0.5
            d[loop(i, phase)] = 0
        }
        d[dry] = 0.7071
        d[master] = 0.7071
        d[trails] = 0
        d[safety] = 1
        d[wet] = 0.7071
        d[padX] = 0.5
        d[padY] = 0.5
        return d
    }()
}

/// Knob position (0...1) -> real value. Used by both DSP and UI so the labels are honest.
nonisolated enum Map {
    static func gain(_ v: Float) -> Float { 2 * v * v }            // 0.707 = unity, max +6 dB
    static func fb(_ v: Float) -> Float { 1.5 * v * v }            // up to 1.5x: enough to self-oscillate
    static func makeup(_ v: Float) -> Float { powf(4, 2 * v - 1) } // -12 dB ... +12 dB, 0.5 = unity
    static func hpf(_ v: Float) -> Float { 20 * powf(200, v) }     // 20 Hz ... 4 kHz
    static func lpf(_ v: Float) -> Float { 200 * powf(100, v) }    // 200 Hz ... 20 kHz
    static func phaseHz(_ v: Float) -> Float { 20000 * powf(0.0025, v) } // all-pass corner 20 kHz ... 50 Hz

    /// The mix pad: how loud each loop is for a puck position (x, y in 0...1, 0.5 = centre).
    /// Pushing toward a loop's slice brings it up; the centre is an equal mix. Equal power,
    /// so the overall level stays steady wherever the puck is.
    /// Loop directions on screen (y down): A at -30°, B at 90°, C at 210°.
    static func padGains(_ x: Float, _ y: Float) -> (Float, Float, Float) {
        var px = 2 * x - 1, py = 2 * y - 1
        let len = sqrtf(px * px + py * py)
        if len > 1 { px /= len; py /= len }
        let a = max(0, (1 + 2 * (px * 0.8660254 - py * 0.5)) / 3)
        let b = max(0, (1 + 2 * py) / 3)
        let c = max(0, (1 + 2 * (-px * 0.8660254 - py * 0.5)) / 3)
        let s = a + b + c
        guard s > 0 else { return (0.57735, 0.57735, 0.57735) }
        return (sqrtf(a / s), sqrtf(b / s), sqrtf(c / s))
    }
}

/// Level meters (peak, decaying), written by the audio thread, read by the UI.
/// Per loop, the six stages from the rim inward, then the output.
nonisolated enum Meter {
    static let input = 0      // what enters the loop: PRE + feedback (outer ring)
    static let filtered = 1   // after HPF / LPF (filter ring)
    static let send = 2       // after MAKEUP, into the effects (makeup ring)
    static let effects = 3    // back from the effects (effects ring)
    static let phase = 4      // after PHASE / INV (phase ring); also what the sends tap
    static let mix = 5        // this loop's share of the output (mix pad)
    static func at(_ loop: Int, _ stage: Int) -> Int { loop * 6 + stage }
    static let output = 18
    static let count = 19
}

// ramp slots (smoothed gains)
nonisolated enum R {
    static let pre = 0, mix = 3, makeup = 6, sign = 9, fb = 12, dry = 21, master = 22
    static let count = 23
}

/// Lets Swift pick the pointer type a function expects (works in both targets).
@inline(__always) nonisolated func typedPointer<T>(_ raw: UnsafeMutableRawPointer) -> UnsafeMutablePointer<T> {
    raw.assumingMemoryBound(to: T.self)
}

@inline(__always) nonisolated func softClip(_ x: Float) -> Float {
    if x > 3 { return 1 }
    if x < -3 { return -1 }
    let x2 = x * x
    return x * (27 + x2) / (27 + 9 * x2)
}

/// Channel clipper, like the end of a mixer channel: clean up to 0.7 (about -3 dB),
/// then rounds off smoothly into a ceiling of 1.0. Never flattens hard, so loops keep moving.
@inline(__always) nonisolated func channelClip(_ x: Float) -> Float {
    let a = abs(x)
    if a <= 0.7 { return x }
    let y = 0.7 + 0.3 * tanhf((a - 0.7) / 0.3)
    return x < 0 ? -y : y
}

nonisolated func fourCC(_ s: String) -> FourCharCode {
    var r: FourCharCode = 0
    for u in s.utf8.prefix(4) { r = (r << 8) | FourCharCode(u) }
    return r
}

nonisolated struct BQ {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    static func make(_ f: Float, _ sr: Float, high: Bool) -> BQ {
        let w = 2 * Float.pi * f / sr
        let c = cosf(w), s = sinf(w)
        let alpha = s / (2 * 0.70710678)
        let a0 = 1 + alpha
        var q = BQ()
        if high {
            q.b0 = (1 + c) / 2 / a0; q.b1 = -(1 + c) / a0; q.b2 = q.b0
        } else {
            q.b0 = (1 - c) / 2 / a0; q.b1 = (1 - c) / a0; q.b2 = q.b0
        }
        q.a1 = -2 * c / a0
        q.a2 = (1 - alpha) / a0
        return q
    }
}

// MARK: - One hosted plugin, rendered from inside our own audio callback

nonisolated final class SlotRenderer: @unchecked Sendable {
    let renderBlock: AURenderBlock
    let channels: Int
    let inL: UnsafeMutablePointer<Float>, inR: UnsafeMutablePointer<Float>
    let outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>
    let outABL: UnsafeMutableAudioBufferListPointer
    var pull: AURenderPullInputBlock!
    /// Read by the audio thread; flipping it never needs the engine paused.
    var bypassed = false
    /// Render flags. Raw memory, because the app and the plugin target import
    /// the flags type differently (the plugin template enables C++ interop).
    let flagsRaw = UnsafeMutableRawPointer.allocate(byteCount: 8, alignment: 8)

    init(renderBlock: @escaping AURenderBlock, channels: Int) {
        self.renderBlock = renderBlock
        self.channels = channels
        self.inL = KleinDSP.makeBuffer(); self.inR = KleinDSP.makeBuffer()
        self.outL = KleinDSP.makeBuffer(); self.outR = KleinDSP.makeBuffer()
        self.outABL = AudioBufferList.allocate(maximumBuffers: channels)
        let sL = inL, sR = inR, ch = channels
        self.pull = { _, _, frames, _, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            let bytes = Int(frames) * MemoryLayout<Float>.size
            for c in 0..<list.count {
                let src = (c == 0 || ch == 1) ? sL : sR
                if let d = list[c].mData {
                    if d != UnsafeMutableRawPointer(src) { d.copyMemory(from: src, byteCount: bytes) }
                } else {
                    list[c].mData = UnsafeMutableRawPointer(src)
                }
                list[c].mDataByteSize = UInt32(bytes)
            }
            return noErr
        }
    }

    deinit {
        free(outABL.unsafeMutablePointer)
        flagsRaw.deallocate()
        inL.deallocate(); inR.deallocate(); outL.deallocate(); outR.deallocate()
    }

    /// Reads inL/inR, writes outL/outR.
    func render(frames n: Int, timestamp: UnsafePointer<AudioTimeStamp>) {
        if channels == 1 {
            for f in 0..<n { inL[f] = 0.5 * (inL[f] + inR[f]) }
        }
        let bytes = UInt32(n * MemoryLayout<Float>.size)
        for c in 0..<outABL.count {
            outABL[c].mNumberChannels = 1
            outABL[c].mDataByteSize = bytes
            outABL[c].mData = UnsafeMutableRawPointer(c == 0 ? outL : outR)
        }
        flagsRaw.storeBytes(of: UInt32(0), as: UInt32.self)
        let status = renderBlock(typedPointer(flagsRaw), timestamp, AUAudioFrameCount(n), 0, outABL.unsafeMutablePointer, pull)
        if status != noErr {
            // plugin failed: behave like a patch cable
            outL.update(from: inL, count: n)
            outR.update(from: channels == 1 ? inL : inR, count: n)
            return
        }
        for c in 0..<outABL.count {
            let dst = c == 0 ? outL : outR
            if let d = outABL[c].mData, d != UnsafeMutableRawPointer(dst) {
                dst.update(from: d.assumingMemoryBound(to: Float.self), count: n)
            }
        }
        if channels == 1 { outR.update(from: outL, count: n) }
    }
}

// MARK: - The Klein Bottle signal flow

nonisolated final class KleinDSP: @unchecked Sendable {
    static let maxFrames = 4096

    /// Knob targets, written by the UI thread, read by the audio thread.
    let params = UnsafeMutablePointer<Float>.allocate(capacity: P.count)
    var sampleRate: Float = 48000
    /// Each loop runs its effects in series. Guarded by `chainLock`: the main thread
    /// swaps chains under the lock, the audio thread only ever *tries* the lock, so it never waits.
    private var chains: [[SlotRenderer]] = [[], [], []]
    private let chainLock: UnsafeMutablePointer<os_unfair_lock> = {
        let l = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        l.initialize(to: os_unfair_lock())
        return l
    }()
    private let isExt: UnsafeMutablePointer<Float> = {
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 3)
        r.initialize(repeating: 0, count: 3)
        return r
    }()

    let inL: UnsafeMutablePointer<Float>, inR: UnsafeMutablePointer<Float>
    let outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>
    let sendL: [UnsafeMutablePointer<Float>], sendR: [UnsafeMutablePointer<Float>]
    /// Loop returns. They double as the feedback memory: the sends of the next
    /// buffer read the returns of the previous one (one buffer of loop delay).
    let retL: [UnsafeMutablePointer<Float>], retR: [UnsafeMutablePointer<Float>]
    /// Each loop's share of the output (after effects, mix pad, WET and MASTER), for recording
    /// loops separately: the app sends them over the bridge, the plugin plays them on Loop A-C.
    let stemL: [UnsafeMutablePointer<Float>], stemR: [UnsafeMutablePointer<Float>]
    /// Plugin: whether this cycle was processed by the app (then Loop A-C carry the stems).
    private var lastBridged = false
    let noise: UnsafeMutablePointer<Float>
    let state = UnsafeMutablePointer<Float>.allocate(capacity: 48)
    /// DC blocker memory per loop and channel (last input, last output).
    let dcState: UnsafeMutablePointer<Float> = {
        let d = UnsafeMutablePointer<Float>.allocate(capacity: 12)
        d.initialize(repeating: 0, count: 12)
        return d
    }()
    let gates = UnsafeMutablePointer<Float>.allocate(capacity: 12)
    let ramp = UnsafeMutablePointer<Float>.allocate(capacity: 32)
    let step = UnsafeMutablePointer<Float>.allocate(capacity: 32)
    let target = UnsafeMutablePointer<Float>.allocate(capacity: 32)
    let inABL: UnsafeMutableAudioBufferListPointer
    let mainABL: UnsafeMutableAudioBufferListPointer
    /// Peak levels per stage (see `Meter`).
    let meters: UnsafeMutablePointer<Float> = {
        let m = UnsafeMutablePointer<Float>.allocate(capacity: 32)
        m.initialize(repeating: 0, count: 32)
        return m
    }()

    /// Plugin only: the loops leave through Send A-C output busses and come back through
    /// Return A-C input busses, so the effects are whatever you put on those AUM channels.
    /// (iOS doesn't let a plugin inside AUM load third-party plugins itself.)
    var multiBus = false

    /// Bridge between the plugin (in AUM) and the app, through shared memory.
    /// 0 = off, 1 = this is the app (serves the plugin), 2 = this is the plugin (asks the app).
    var bridgeRole = 0
    var bridge: BridgeMemory?
    /// Plugin only: 1 = process in the app when it's running, 0 = always use the plugin's own engine.
    var useApp: Float = 1

    /// App: the tempo/transport the hosted effects see (follows AUM while bridged).
    let transport = HostTransport()
    /// Plugin: AUM's tempo and transport, captured when AUM allocates the plugin.
    var hostMusicalContext: AUHostMusicalContextBlock?
    var hostTransportState: AUHostTransportStateBlock?
    private var lastSampleTime: Double = -1
    private var processing = false

    private var prevN = 0
    private var lastPing: Float = 0
    private var lastReset: Float = 0
    private var pingLeft = 0
    private var noiseSeed: UInt32 = 22222

    static func makeBuffer() -> UnsafeMutablePointer<Float> {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        p.initialize(repeating: 0, count: maxFrames)
        return p
    }

    init() {
        inL = Self.makeBuffer(); inR = Self.makeBuffer()
        outL = Self.makeBuffer(); outR = Self.makeBuffer()
        sendL = (0..<3).map { _ in Self.makeBuffer() }
        sendR = (0..<3).map { _ in Self.makeBuffer() }
        retL = (0..<3).map { _ in Self.makeBuffer() }
        retR = (0..<3).map { _ in Self.makeBuffer() }
        stemL = (0..<3).map { _ in Self.makeBuffer() }
        stemR = (0..<3).map { _ in Self.makeBuffer() }
        noise = Self.makeBuffer()
        inABL = AudioBufferList.allocate(maximumBuffers: 2)
        mainABL = AudioBufferList.allocate(maximumBuffers: 2)
        for i in 0..<P.count { params[i] = P.defaults[i] }
        state.initialize(repeating: 0, count: 48)
        gates.initialize(repeating: 0, count: 12)
        ramp.initialize(repeating: 0, count: 32)
        step.initialize(repeating: 0, count: 32)
        target.initialize(repeating: 0, count: 32)
    }

    func makeRenderer(renderBlock: @escaping AURenderBlock, channels: Int) -> SlotRenderer {
        SlotRenderer(renderBlock: renderBlock, channels: channels)
    }

    /// Main thread: hand a new chain to the audio thread.
    func setChain(_ loop: Int, _ renderers: [SlotRenderer]) {
        os_unfair_lock_lock(chainLock)
        chains[loop] = renderers
        os_unfair_lock_unlock(chainLock)
    }

    func prepare(sampleRate sr: Double) {
        sampleRate = Float(sr)
        pingLeft = 0
        clear()
    }

    func clear() {
        state.update(repeating: 0, count: 48)
        dcState.update(repeating: 0, count: 12)
        for i in 0..<3 {
            retL[i].update(repeating: 0, count: Self.maxFrames)
            retR[i].update(repeating: 0, count: Self.maxFrames)
        }
        prevN = 0
        lastSampleTime = -1
    }

    func makeRenderBlock() -> AUInternalRenderBlock {
        return { [self] flags, timestamp, frameCount, outputBus, outputData, _, pullInput in
            let n = Int(frameCount)
            if n > KleinDSP.maxFrames { return kAudioUnitErr_TooManyFramesToProcess }
            guard let pullInput else { return kAudioUnitErr_NoConnection }
            if multiBus {
                return renderMultiBus(flags: UnsafeMutableRawPointer(flags), timestamp: timestamp, frames: n,
                                      bus: outputBus, output: outputData, pull: pullInput)
            }
            let bytes = UInt32(n * MemoryLayout<Float>.size)
            for c in 0..<2 {
                inABL[c].mNumberChannels = 1
                inABL[c].mDataByteSize = bytes
                inABL[c].mData = UnsafeMutableRawPointer(c == 0 ? inL : inR)
            }
            let status = pullInput(flags, timestamp, frameCount, 0, inABL.unsafeMutablePointer)
            if status != noErr { return status }
            for c in 0..<2 {
                let dst = c == 0 ? inL : inR
                if let d = inABL[c].mData, d != UnsafeMutableRawPointer(dst) {
                    dst.update(from: d.assumingMemoryBound(to: Float.self), count: n)
                }
            }
            var bridged = false
            if bridgeRole == 1, let b = bridge {
                bridged = b.appTakeInput(l: inL, r: inR, frames: n)
            }
            transport.bridged = bridged
            let out = UnsafeMutableAudioBufferListPointer(outputData)
            process(frames: n, timestamp: timestamp, output: out)
            transport.advance(frames: n)
            if bridged, let b = bridge, out.count >= 2,
               let l = out[0].mData, let r = out[1].mData {
                let lf = l.assumingMemoryBound(to: Float.self)
                let rf = r.assumingMemoryBound(to: Float.self)
                b.appGiveOutput(l: lf, r: rf, stemL: stemL, stemR: stemR, frames: n)
                b.publishMeters(meters, count: Meter.count)
                // AUM plays the result, so the app stays quiet
                lf.update(repeating: 0, count: n)
                rf.update(repeating: 0, count: n)
            }
            return noErr
        }
    }

    /// Peak meter with a quick decay (about 20 dB in a tenth of a second).
    @inline(__always) private func meter(_ i: Int, _ peak: Float) {
        meters[i] = max(meters[i] * 0.88, peak.isFinite ? peak : 0)
    }

    /// Pulls one input bus into two of our buffers. Silence if the bus isn't connected.
    private func pullBus(_ bus: Int, into l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>,
                         frames n: Int, flags: UnsafeMutableRawPointer,
                         timestamp: UnsafePointer<AudioTimeStamp>, pull: AURenderPullInputBlock) {
        let bytes = UInt32(n * MemoryLayout<Float>.size)
        for c in 0..<2 {
            inABL[c].mNumberChannels = 1
            inABL[c].mDataByteSize = bytes
            inABL[c].mData = UnsafeMutableRawPointer(c == 0 ? l : r)
        }
        let status = pull(typedPointer(flags), timestamp, AUAudioFrameCount(n), bus, inABL.unsafeMutablePointer)
        if status != noErr {
            l.update(repeating: 0, count: n)
            r.update(repeating: 0, count: n)
            return
        }
        for c in 0..<2 {
            let dst = c == 0 ? l : r
            if let d = inABL[c].mData, d != UnsafeMutableRawPointer(dst) {
                dst.update(from: d.assumingMemoryBound(to: Float.self), count: n)
            }
        }
    }

    /// Plugin, audio thread: read AUM's tempo/transport and share it with the app.
    private func publishHostTransport(to b: BridgeMemory) {
        var tempo = 120.0, sigNum = 4.0, beat = 0.0, downbeat = 0.0
        var sigDen = 4, offset = 0
        var valid = false
        if let mc = hostMusicalContext {
            valid = mc(&tempo, &sigNum, &sigDen, &beat, &offset, &downbeat)
        }
        var flags = AUHostTransportStateFlags()
        var sample = 0.0, cs = 0.0, ce = 0.0
        if let ts = hostTransportState {
            _ = ts(&flags, &sample, &cs, &ce)
        }
        b.publishTransport(valid: valid, tempo: tempo, sigNum: sigNum, sigDen: sigDen, beat: beat,
                           downbeat: downbeat, flags: flags.rawValue, samplePosition: sample,
                           cycleStart: cs, cycleEnd: ce)
    }

    /// AUM asks for each output bus separately. The first request of a cycle runs the
    /// whole Klein Bottle once; the other busses are served from what it produced.
    private func renderMultiBus(flags: UnsafeMutableRawPointer,
                                timestamp: UnsafePointer<AudioTimeStamp>, frames n: Int, bus: Int,
                                output: UnsafeMutablePointer<AudioBufferList>,
                                pull: AURenderPullInputBlock) -> AUAudioUnitStatus {
        let t = timestamp.pointee.mSampleTime
        if !processing && t != lastSampleTime {
            processing = true
            pullBus(0, into: inL, inR, frames: n, flags: flags, timestamp: timestamp, pull: pull)

            // Bridge: if the app is running, it does the processing (with your effects).
            var bridged = false
            if bridgeRole == 2, let b = bridge {
                publishHostTransport(to: b)
                bridged = b.pluginExchange(inL: inL, inR: inR, outL: outL, outR: outR,
                                           stemL: stemL, stemR: stemR,
                                           frames: n, wants: useApp > 0.5)
            }
            lastBridged = bridged

            if bridged {
                for i in 0..<3 {
                    sendL[i].update(repeating: 0, count: n)
                    sendR[i].update(repeating: 0, count: n)
                }
            } else {
                // Own engine. Returns: if AUM asks for our sends while we pull these, it gets
                // the previous cycle's sends (they haven't been overwritten yet).
                for i in 0..<3 {
                    pullBus(i + 1, into: retL[i], retR[i], frames: n, flags: flags, timestamp: timestamp, pull: pull)
                }
                let bytes = UInt32(n * MemoryLayout<Float>.size)
                for c in 0..<2 {
                    mainABL[c].mNumberChannels = 1
                    mainABL[c].mDataByteSize = bytes
                    mainABL[c].mData = UnsafeMutableRawPointer(c == 0 ? outL : outR)
                }
                process(frames: n, timestamp: timestamp, output: mainABL)
            }
            lastSampleTime = t
            processing = false
        }

        let srcL: UnsafeMutablePointer<Float>, srcR: UnsafeMutablePointer<Float>
        if bus >= 1 && bus <= 3 {
            // Processed in the app: each loop's own output (for recording loops separately).
            // Own engine: the loop's send, to run through effects on an AUM channel.
            if lastBridged {
                srcL = stemL[bus - 1]; srcR = stemR[bus - 1]
            } else {
                srcL = sendL[bus - 1]; srcR = sendR[bus - 1]
            }
        } else {
            srcL = outL; srcR = outR
        }
        let out = UnsafeMutableAudioBufferListPointer(output)
        let bytes = UInt32(n * MemoryLayout<Float>.size)
        for c in 0..<min(2, out.count) {
            let src = c == 0 ? srcL : srcR
            if let d = out[c].mData {
                if d != UnsafeMutableRawPointer(src) { d.copyMemory(from: src, byteCount: Int(bytes)) }
            } else {
                out[c].mData = UnsafeMutableRawPointer(src)
            }
            out[c].mDataByteSize = bytes
        }
        return noErr
    }

    /// Variable phase (all-pass) and polarity invert on each loop's return.
    private func processReturns(frames n: Int, external: Bool) {
        let p = params
        let sr = sampleRate
        for i in 0..<3 where (isExt[i] > 0.5) == external {
            let pk = p[P.loop(i, P.phase)]
            let useAP = pk > 0.001
            var a: Float = 0
            if useAP {
                let t = tanf(Float.pi * min(Map.phaseHz(pk), sr * 0.45) / sr)
                a = (t - 1) / (t + 1)
            }
            let g0 = ramp[R.sign + i], gs = step[R.sign + i]
            var m3: Float = 0, m4: Float = 0
            defer {
                meter(Meter.at(i, Meter.effects), m3)
                meter(Meter.at(i, Meter.phase), m4)
            }
            // DC blocker (about 8 Hz): an overdriven loop can't get stuck at a silent, flat level.
            let dcR = 1 - 2 * Float.pi * 8 / sr
            for c in 0..<2 {
                let b = c == 0 ? retL[i] : retR[i]
                let st = state + (i * 2 + c) * 8
                let dc = dcState + (i * 2 + c) * 2
                for f in 0..<n {
                    var v = b[f]
                    if !v.isFinite { v = 0 }
                    m3 = max(m3, abs(v))
                    if useAP {
                        let y = a * v + st[6] - a * st[7]
                        st[6] = v; st[7] = y
                        v = y.isFinite ? y : 0
                    }
                    let y = v - dc[0] + dcR * dc[1]
                    dc[0] = v
                    dc[1] = y.isFinite ? y : 0
                    // Channel clipper at the end of the loop
                    b[f] = channelClip(dc[1] * (g0 + gs * Float(f + 1)))
                    m4 = max(m4, abs(b[f]))
                }
            }
        }
    }

    func process(frames n: Int, timestamp: UnsafePointer<AudioTimeStamp>, output: UnsafeMutableAudioBufferListPointer) {
        let p = params
        let sr = sampleRate

        if p[P.reset] != lastReset { lastReset = p[P.reset]; clear() }
        if p[P.ping] != lastPing { lastPing = p[P.ping]; pingLeft = Int(sr * 0.03) }

        // Ping: a 30 ms noise burst to kick the loops into life
        let pingLength = sr * 0.03
        for f in 0..<n {
            if pingLeft > 0 {
                noiseSeed = noiseSeed &* 1664525 &+ 1013904223
                let r = Float(noiseSeed >> 9) / Float(1 << 23) * 2 - 1
                noise[f] = r * 0.6 * (Float(pingLeft) / pingLength)
                pingLeft -= 1
            } else {
                noise[f] = 0
            }
        }

        // TRAILS: what keeps running when a loop's footswitch is off
        //   NONE  - the loop is completely silent
        //   SENDS - feedback paths stay alive, main input and return to the mix are cut
        //   ALL   - only fresh input is cut, everything else rings out
        let trails = Int(p[P.trails].rounded())
        let safety = p[P.safety] > 0.5
        for i in 0..<3 {
            let on = p[P.loop(i, P.on)] > 0.5
            var gIn: Float = 1, gFbIn: Float = 1, gRet: Float = 1, gFbOut: Float = 1
            if !on {
                switch trails {
                case 2: gIn = 0
                case 1: gIn = 0; gRet = 0
                default: gIn = 0; gFbIn = 0; gRet = 0; gFbOut = 0
                }
            }
            gates[i] = gIn; gates[3 + i] = gFbIn; gates[6 + i] = gRet; gates[9 + i] = gFbOut
        }

        let pad = Map.padGains(p[P.padX], p[P.padY])
        let wet = Map.gain(p[P.wet])
        for i in 0..<3 {
            let padGain: Float = i == 0 ? pad.0 : (i == 1 ? pad.1 : pad.2)
            target[R.pre + i] = Map.gain(p[P.loop(i, P.pre)]) * gates[i]
            target[R.mix + i] = padGain * wet * gates[6 + i]
            target[R.makeup + i] = Map.makeup(p[P.loop(i, P.makeup)])
            target[R.sign + i] = p[P.loop(i, P.invert)] > 0.5 ? -1 : 1
            for j in 0..<3 {
                target[R.fb + j * 3 + i] = Map.fb(p[P.fb(j, i)]) * gates[9 + j] * gates[3 + i]
            }
        }
        target[R.dry] = Map.gain(p[P.dry])
        target[R.master] = Map.gain(p[P.master])
        let inv = 1 / Float(n)
        for r in 0..<R.count { step[r] = (target[r] - ramp[r]) * inv }

        // Which loops go out to AUM this cycle
        for i in 0..<3 { isExt[i] = multiBus ? 1 : 0 }

        // AUM loops: their returns just came back, so process them first and
        // feed them straight into this cycle's sends.
        processReturns(frames: n, external: true)

        // 1. SENDS: input * PRE + feedback from all loops -> HPF -> LPF -> makeup
        // Feedback reads the returns: this cycle's for AUM loops, last cycle's for inside loops.
        let pv0 = isExt[0] > 0.5 ? n : prevN
        let pv1 = isExt[1] > 0.5 ? n : prevN
        let pv2 = isExt[2] > 0.5 ? n : prevN
        for i in 0..<3 {
            let hk = p[P.loop(i, P.hpf)], lk = p[P.loop(i, P.lpf)]
            let steep = p[P.loop(i, P.slope)] > 0.5
            let useH = hk > 0.001, useL = lk < 0.999
            let hf = min(Map.hpf(hk), sr * 0.45), lf = min(Map.lpf(lk), sr * 0.45)
            let hq = BQ.make(hf, sr, high: true), lq = BQ.make(lf, sr, high: false)
            let ha = 1 - expf(-2 * Float.pi * hf / sr), la = 1 - expf(-2 * Float.pi * lf / sr)
            let pr0 = ramp[R.pre + i], prs = step[R.pre + i]
            let mk0 = ramp[R.makeup + i], mks = step[R.makeup + i]
            let f00 = ramp[R.fb + i], f0s = step[R.fb + i]
            let f10 = ramp[R.fb + 3 + i], f1s = step[R.fb + 3 + i]
            let f20 = ramp[R.fb + 6 + i], f2s = step[R.fb + 6 + i]
            let pingGain: Float = p[P.loop(i, P.on)] > 0.5 ? 1 : 0
            var m0: Float = 0, m1: Float = 0, m2: Float = 0
            for c in 0..<2 {
                let x = c == 0 ? inL : inR
                let s = c == 0 ? sendL[i] : sendR[i]
                let b0 = c == 0 ? retL[0] : retR[0]
                let b1 = c == 0 ? retL[1] : retR[1]
                let b2 = c == 0 ? retL[2] : retR[2]
                let st = state + (i * 2 + c) * 8
                for f in 0..<n {
                    let k = Float(f + 1)
                    var v = x[f] * (pr0 + prs * k) + noise[f] * pingGain
                    if f < pv0 { v += b0[f] * (f00 + f0s * k) }
                    if f < pv1 { v += b1[f] * (f10 + f1s * k) }
                    if f < pv2 { v += b2[f] * (f20 + f2s * k) }
                    m0 = max(m0, abs(v))
                    if useH {
                        if steep {
                            let y = hq.b0 * v + st[0]
                            st[0] = hq.b1 * v - hq.a1 * y + st[1]
                            st[1] = hq.b2 * v - hq.a2 * y
                            v = y
                        } else {
                            st[4] += ha * (v - st[4]); v -= st[4]
                        }
                    }
                    if useL {
                        if steep {
                            let y = lq.b0 * v + st[2]
                            st[2] = lq.b1 * v - lq.a1 * y + st[3]
                            st[3] = lq.b2 * v - lq.a2 * y
                            v = y
                        } else {
                            st[5] += la * (v - st[5]); v = st[5]
                        }
                    }
                    m1 = max(m1, abs(v))
                    v *= mk0 + mks * k
                    v = safety ? softClip(v) : max(-16, min(16, v))
                    m2 = max(m2, abs(v))
                    if !v.isFinite {
                        v = 0
                        for z in 0..<8 { st[z] = 0 }
                    }
                    s[f] = v
                }
            }
            meter(Meter.at(i, Meter.input), m0)
            meter(Meter.at(i, Meter.filtered), m1)
            meter(Meter.at(i, Meter.send), m2)
        }

        // 2. EFFECTS: run each inside loop's chain in series (an empty loop is a patch cable).
        // If the main thread is swapping a chain right now, skip effects for this one buffer.
        let locked = os_unfair_lock_trylock(chainLock)
        for i in 0..<3 where isExt[i] < 0.5 {
            var srcL = sendL[i], srcR = sendR[i]
            if locked {
                for unit in chains[i] where !unit.bypassed {
                    unit.inL.update(from: srcL, count: n)
                    unit.inR.update(from: srcR, count: n)
                    unit.render(frames: n, timestamp: timestamp)
                    srcL = unit.outL
                    srcR = unit.outR
                }
            }
            retL[i].update(from: srcL, count: n)
            retR[i].update(from: srcR, count: n)
        }
        if locked { os_unfair_lock_unlock(chainLock) }

        // 3. RETURNS: variable phase (all-pass) and polarity invert
        processReturns(frames: n, external: false)

        // 4. OUTPUT: DRY + MIX of each loop -> MASTER
        let d0 = ramp[R.dry], ds = step[R.dry]
        let ms0 = ramp[R.master], mss = step[R.master]
        let m00 = ramp[R.mix], m0s = step[R.mix]
        let m10 = ramp[R.mix + 1], m1s = step[R.mix + 1]
        let m20 = ramp[R.mix + 2], m2s = step[R.mix + 2]
        for i in 0..<3 {
            meter(Meter.at(i, Meter.mix), meters[Meter.at(i, Meter.phase)] * target[R.mix + i])
        }
        var mOut: Float = 0
        defer { meter(Meter.output, mOut) }
        for c in 0..<min(2, output.count) {
            if output[c].mData == nil { output[c].mData = UnsafeMutableRawPointer(c == 0 ? outL : outR) }
            output[c].mDataByteSize = UInt32(n * MemoryLayout<Float>.size)
            let o = output[c].mData!.assumingMemoryBound(to: Float.self)
            let x = c == 0 ? inL : inR
            let q0 = c == 0 ? retL[0] : retR[0]
            let q1 = c == 0 ? retL[1] : retR[1]
            let q2 = c == 0 ? retL[2] : retR[2]
            let s0 = c == 0 ? stemL[0] : stemR[0]
            let s1 = c == 0 ? stemL[1] : stemR[1]
            let s2 = c == 0 ? stemL[2] : stemR[2]
            for f in 0..<n {
                let k = Float(f + 1)
                let ms = ms0 + mss * k
                let a = q0[f] * (m00 + m0s * k), b = q1[f] * (m10 + m1s * k), cc = q2[f] * (m20 + m2s * k)
                s0[f] = (a * ms).isFinite ? max(-4, min(4, a * ms)) : 0
                s1[f] = (b * ms).isFinite ? max(-4, min(4, b * ms)) : 0
                s2[f] = (cc * ms).isFinite ? max(-4, min(4, cc * ms)) : 0
                var v = x[f] * (d0 + ds * k) + a + b + cc
                v *= ms
                v = safety ? softClip(v) : max(-1, min(1, v))
                o[f] = v.isFinite ? v : 0
                mOut = max(mOut, abs(o[f]))
            }
        }

        prevN = n
        for r in 0..<R.count { ramp[r] = target[r] }
    }
}

// MARK: - The core as an Audio Unit
// The app runs it inside AVAudioEngine; the AUv3 plugin hands it straight to AUM.

nonisolated final class KleinCoreAU: AUAudioUnit {
    let dsp = KleinDSP()
    private var inBusArray: AUAudioUnitBusArray!
    private var outBusArray: AUAudioUnitBusArray!

    static let pingAddress = 100
    static let panicAddress = 101

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        // The app's internal core ("kbcr") has one input and one output. The AUM plugin
        // also gets Loop A-C outputs and Return A-C inputs (multi-bus). While the app processes,
        // Loop A-C carry each loop's output; on the plugin's own engine, each loop's send.
        let multiBus = componentDescription.componentSubType != fourCC("kbcr")
        dsp.multiBus = multiBus
        if multiBus {
            dsp.bridgeRole = 2
            dsp.bridge = BridgeMemory.shared
        }
        var ins: [AUAudioUnitBus] = []
        var outs: [AUAudioUnitBus] = []
        let mainIn = try AUAudioUnitBus(format: fmt)
        mainIn.name = "Input"
        let mainOut = try AUAudioUnitBus(format: fmt)
        mainOut.name = "Output"
        ins.append(mainIn)
        outs.append(mainOut)
        if multiBus {
            for name in ["A", "B", "C"] {
                let r = try AUAudioUnitBus(format: fmt)
                r.name = "Return \(name)"
                ins.append(r)
                let snd = try AUAudioUnitBus(format: fmt)
                snd.name = "Loop \(name)"
                outs.append(snd)
            }
        }
        inBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: ins)
        outBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: outs)
        maximumFramesToRender = AUAudioFrameCount(KleinDSP.maxFrames)
        buildParameterTree()
    }

    override var inputBusses: AUAudioUnitBusArray { inBusArray }
    override var outputBusses: AUAudioUnitBusArray { outBusArray }
    override var channelCapabilities: [NSNumber] { [2, 2] }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        dsp.prepare(sampleRate: outBusArray[0].format.sampleRate)
        dsp.transport.sampleRate = outBusArray[0].format.sampleRate
        if dsp.bridgeRole == 2 {
            dsp.bridge?.setRate(outBusArray[0].format.sampleRate, plugin: true)
            // Apple's advice: grab the host's blocks here, use them on the audio thread.
            dsp.hostMusicalContext = musicalContextBlock
            dsp.hostTransportState = transportStateBlock
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock { dsp.makeRenderBlock() }

    // MARK: Parameters (what AUM sees for MIDI mapping and automation)

    private func buildParameterTree() {
        var list: [AUParameter] = []
        let flags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable]
        func add(_ id: String, _ name: String, _ address: Int,
                 unit: AudioUnitParameterUnit = .generic, max: Float = 1, strings: [String]? = nil) {
            let p = AUParameterTree.createParameter(
                withIdentifier: id, name: name, address: AUParameterAddress(address),
                min: 0, max: max, unit: unit, unitName: nil, flags: flags,
                valueStrings: strings, dependentParameters: nil)
            p.value = address < P.count ? self.dsp.params[address] : 0
            list.append(p)
        }
        let names = ["A", "B", "C"]
        for i in 0..<3 {
            let n = names[i]
            add("pre\(n)", "\(n) Pre", P.loop(i, P.pre))
            add("hpf\(n)", "\(n) HPF", P.loop(i, P.hpf))
            add("lpf\(n)", "\(n) LPF", P.loop(i, P.lpf))
            add("slope\(n)", "\(n) Filter slope", P.loop(i, P.slope), unit: .indexed, strings: ["6 dB", "12 dB"])
            add("makeup\(n)", "\(n) Makeup", P.loop(i, P.makeup))
            add("phase\(n)", "\(n) Phase", P.loop(i, P.phase))
            add("invert\(n)", "\(n) Invert", P.loop(i, P.invert), unit: .boolean)
            add("on\(n)", "\(n) On", P.loop(i, P.on), unit: .boolean)
        }
        for from in 0..<3 {
            for to in 0..<3 {
                let name = from == to ? "\(names[from]) Self feedback" : "Feedback \(names[from])→\(names[to])"
                add("fb\(names[from])\(names[to])", name, P.fb(from, to))
            }
        }
        add("dry", "Dry", P.dry)
        add("wet", "Wet", P.wet)
        add("mixX", "Mix pad X", P.padX)
        add("mixY", "Mix pad Y", P.padY)
        add("master", "Master", P.master)
        add("trails", "Trails", P.trails, unit: .indexed, max: 2, strings: ["None", "Sends", "All"])
        add("safety", "Safety clip", P.safety, unit: .boolean)
        add("ping", "Ping", Self.pingAddress, unit: .boolean)
        add("panic", "Panic", Self.panicAddress, unit: .boolean)

        let tree = AUParameterTree.createTree(withChildren: list)
        let engine = self.dsp
        tree.implementorValueObserver = { param, value in
            let a = Int(param.address)
            if a < P.count && a != P.ping && a != P.reset {
                engine.params[a] = value
            } else if a == KleinCoreAU.pingAddress {
                if value > 0.5 { engine.params[P.ping] += 1 }
            } else if a == KleinCoreAU.panicAddress {
                if value > 0.5 {
                    for from in 0..<3 { for to in 0..<3 { engine.params[P.fb(from, to)] = 0 } }
                    engine.params[P.reset] += 1
                }
            }
        }
        tree.implementorValueProvider = { param in
            let a = Int(param.address)
            return (a < P.count && a != P.ping && a != P.reset) ? engine.params[a] : 0
        }
        tree.implementorStringFromValueCallback = { param, valuePtr in
            let v = valuePtr?.pointee ?? param.value
            if let strings = param.valueStrings, !strings.isEmpty {
                let i = Int(v.rounded())
                return strings.indices.contains(i) ? strings[i] : "-"
            }
            if param.unit == .boolean { return v > 0.5 ? "On" : "Off" }
            if let fmt = KnobFormat.forAddress(Int(param.address)) { return fmt.text(v) }
            return String(format: "%.2f", v)
        }
        parameterTree = tree
    }

    // MARK: State (saved inside your AUM session)

    override var fullState: [String: Any]? {
        get {
            var s = super.fullState ?? [:]
            s["kleinValues"] = (0..<P.count).map { NSNumber(value: dsp.params[$0]) }
            s["kleinUseApp"] = NSNumber(value: dsp.useApp)
            return s
        }
        set {
            super.fullState = newValue
            if let u = newValue?["kleinUseApp"] as? NSNumber { dsp.useApp = u.floatValue }
            guard let arr = newValue?["kleinValues"] as? [NSNumber] else { return }
            for (i, n) in arr.enumerated() where i < P.count && i != P.ping && i != P.reset {
                if let p = parameterTree?.parameter(withAddress: AUParameterAddress(i)) {
                    p.value = n.floatValue
                } else {
                    dsp.params[i] = n.floatValue
                }
            }
        }
    }
}

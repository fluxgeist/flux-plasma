import SwiftUI
import UIKit
import AVFoundation
import AudioToolbox
import CoreAudioKit
import Combine

nonisolated struct Preset: Codable, Identifiable {
    var id = UUID()
    var name: String
    var values: [Float]
    var slots: [SlotPreset?]?        // old one-effect-per-loop presets
    var chains: [[SlotPreset]]?      // current format
    var momentary: [Bool]?
}

@MainActor
final class KleinHost: ObservableObject, KleinControlling {
    @Published var values: [Float] = P.defaults
    @Published var momentary: [Bool] = [false, false, false]
    @Published var presets: [Preset] = []
    @Published var status = ""
    @Published var bufferFrames = 256
    @Published var latencyText = ""

    /// Effect chains and plugin windows.
    let chainHost = ChainHost()
    /// Bridge status badge (is the plugin in AUM using us).
    let bridge = BridgeStatus(role: "app")
    /// Keeps the knobs in step with the plugin.
    private let knobSync = KnobSync()
    private var syncTimer: Timer?

    let engine = AVAudioEngine()
    private let inputMixer = AVAudioMixerNode()
    private var coreNode: AVAudioUnit?
    private var core: KleinCoreAU?
    private var sampleRate: Double = 48000
    private var started = false
    private var observers: [NSObjectProtocol] = []

    private static let presetsKey = "kb.presets"
    private static let sessionKey = "kb.session"
    static let coreDesc = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: fourCC("kbcr"),
        componentManufacturer: fourCC("Flux"),
        componentFlags: 0, componentFlagsMask: 0)

    init() {
        loadPresets()
        observers.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.resumeAudio() }
            })
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if raw == AVAudioSession.InterruptionType.ended.rawValue {
                    Task { @MainActor in self?.resumeAudio() }
                }
            })
    }

    // MARK: Engine

    func start() async {
        guard !started else { return }
        started = true

        let granted = await AVAudioApplication.requestRecordPermission()
        if !granted { status = "Microphone access is off, so the input is silent. You can turn it on in Settings." }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try session.setPreferredIOBufferDuration(Double(bufferFrames) / session.sampleRate)
            try await Self.activateSession()
        } catch {
            status = "Audio session problem: \(error.localizedDescription)"
        }
        sampleRate = session.sampleRate

        AUAudioUnit.registerSubclass(KleinCoreAU.self, as: Self.coreDesc, name: "Flux: Klein Core", version: 1)
        do {
            let node = try await AVAudioUnit.instantiate(with: Self.coreDesc, options: [])
            guard let au = node.auAudioUnit as? KleinCoreAU else { status = "Couldn't start the Klein core"; return }
            coreNode = node
            core = au
            for i in 0..<P.count { au.dsp.params[i] = values[i] }
        } catch {
            status = "Couldn't start the Klein core: \(error.localizedDescription)"
            return
        }

        buildGraph()
        if let dsp = core?.dsp {
            dsp.bridge = BridgeMemory.shared
            dsp.bridgeRole = 1
            dsp.transport.bridge = BridgeMemory.shared
            dsp.transport.sampleRate = sampleRate
            BridgeMemory.shared?.setRate(sampleRate, plugin: false)
        }
        startEngine()
        chainHost.dsp = core?.dsp
        chainHost.onChange = { [weak self] in self?.publishChainListing() }
        publishChainListing()
        updateLatency()
        await restoreSession()

        // Knob sync with the plugin
        knobSync.start(values: values, otherAlive: BridgeMemory.shared?.pluginAlive ?? false,
                       apply: applyRemote)
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { t.invalidate(); return }
                self.pollSync()
            }
        }
    }

    /// Jumps over to AUM. Its link scheme isn't documented, so try the likely ones in turn.
    func openAUM() {
        tryOpen(["aum://", "aum.audiobus://"].compactMap { URL(string: $0) })
    }

    private func tryOpen(_ urls: [URL]) {
        guard let url = urls.first else {
            status = "Couldn't open AUM from here. Switch to it yourself."
            return
        }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            if !ok {
                Task { @MainActor in self?.tryOpen(Array(urls.dropFirst())) }
            }
        }
    }

    /// Lets the plugin in AUM show this app's effect chains.
    private func publishChainListing() {
        var listing = ChainListing()
        listing.loops = chainHost.chains.map { items in
            items.map { ChainListing.Entry(id: $0.id, name: $0.name, bypassed: $0.bypassed) }
        }
        listing.write()
    }

    /// Opened from the plugin: kleinbottle://effect?loop=0&id=<uuid> or kleinbottle://add?loop=0.
    /// Returns the loop to show the effect picker for, if that's what was asked.
    func handle(url: URL) -> Int? {
        guard url.scheme == KleinGroup.urlScheme,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let loop = items.first(where: { $0.name == "loop" })?.value.flatMap(Int.init),
              (0..<3).contains(loop) else { return nil }
        switch url.host {
        case "effect":
            if let idText = items.first(where: { $0.name == "id" })?.value,
               let id = UUID(uuidString: idText) {
                chainHost.openWindow(loop: loop, id: id)
            }
            return nil
        case "add":
            return loop
        default:
            return nil
        }
    }

    /// A knob changed on the plugin side: apply it here without publishing it back.
    private func applyRemote(_ i: Int, _ v: Float) {
        values[i] = v
        core?.dsp.params[i] = v
    }

    private func pollSync() {
        knobSync.poll(values: values, apply: applyRemote,
                      ping: { [weak self] in self?.core?.dsp.params[P.ping] += 1 },
                      reset: { [weak self] in self?.core?.dsp.params[P.reset] += 1 })
    }

    private func buildGraph() {
        guard let coreNode else { return }
        let input = engine.inputNode
        let inFormat = input.inputFormat(forBus: 0)
        if inFormat.sampleRate > 0 { sampleRate = inFormat.sampleRate }
        let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        engine.attach(inputMixer)
        engine.attach(coreNode)
        if inFormat.channelCount > 0 {
            engine.connect(input, to: inputMixer, format: inFormat)
        }
        engine.connect(inputMixer, to: coreNode, format: stereo)
        engine.connect(coreNode, to: engine.mainMixerNode, format: stereo)
    }

    func startEngine() {
        guard coreNode != nil, !engine.isRunning else { return }
        engine.prepare()
        do { try engine.start() } catch { status = "Engine didn't start: \(error.localizedDescription)" }
    }

    func setBuffer(_ frames: Int) {
        bufferFrames = frames
        let s = AVAudioSession.sharedInstance()
        // Stop first: changing the hardware buffer under a running engine could leave it silent.
        if engine.isRunning { engine.stop() }
        try? s.setPreferredIOBufferDuration(Double(frames) / s.sampleRate)
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            resumeAudio()
        }
    }

    /// Makes sure audio is running again (after a buffer change, an interruption,
    /// or coming back to the app).
    func resumeAudio() {
        guard coreNode != nil else { return }
        Task {
            try? await Self.activateSession()
            startEngine()
            updateLatency()
        }
    }

    /// Activating the audio session can block for a moment, so it's done off the main thread.
    nonisolated static func activateSession() async throws {
        try await Task.detached(priority: .userInitiated) {
            try AVAudioSession.sharedInstance().setActive(true)
        }.value
    }

    func updateLatency() {
        let s = AVAudioSession.sharedInstance()
        latencyText = String(format: "%.0f frames · loop delay ≈ %.1f ms",
                             s.ioBufferDuration * s.sampleRate, s.ioBufferDuration * 1000)
    }

    // MARK: Knobs

    func set(_ i: Int, _ v: Float) {
        values[i] = v
        core?.dsp.params[i] = v
        knobSync.publish(i, v)
    }

    func toggle(_ i: Int) { set(i, values[i] > 0.5 ? 0 : 1) }

    func meter(_ i: Int) -> Float { core?.dsp.meters[i] ?? 0 }

    func ping() {
        core?.dsp.params[P.ping] += 1
        knobSync.publishPing()
    }

    /// Kills all feedback and clears whatever is ringing inside the loops.
    func panic() {
        for from in 0..<3 { for to in 0..<3 { set(P.fb(from, to), 0) } }
        core?.dsp.params[P.reset] += 1
        knobSync.publishReset()
    }

    func resetKnobs() {
        for i in P.persistent { set(i, P.defaults[i]) }
    }

    // MARK: Presets

    private func currentPreset(named name: String) -> Preset {
        Preset(name: name, values: values, slots: nil, chains: chainHost.snapshot(), momentary: momentary)
    }

    func apply(_ preset: Preset) async {
        var wanted: [[SlotPreset]] = [[], [], []]
        if let c = preset.chains {
            wanted = c
        } else if let old = preset.slots {
            wanted = old.map { slot -> [SlotPreset] in
                if let slot { return [slot] } else { return [] }
            }
        }
        await chainHost.restore(wanted)
        for i in P.persistent where i < preset.values.count { set(i, preset.values[i]) }
        if let m = preset.momentary, m.count == 3 { momentary = m }
    }

    func savePreset(named raw: String) {
        let name = raw.trimmingCharacters(in: .whitespaces)
        presets.append(currentPreset(named: name.isEmpty ? "Preset \(presets.count + 1)" : name))
        persistPresets()
        status = "Saved."
    }

    func deletePreset(_ p: Preset) {
        presets.removeAll { $0.id == p.id }
        persistPresets()
    }

    private func loadPresets() {
        if let data = UserDefaults.standard.data(forKey: Self.presetsKey),
           let list = try? JSONDecoder().decode([Preset].self, from: data) {
            presets = list
        }
    }

    private func persistPresets() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: Self.presetsKey)
        }
    }

    /// Remembers the whole setup when the app goes to the background.
    func saveSession() {
        guard core != nil else { return }
        if let data = try? JSONEncoder().encode(currentPreset(named: "session")) {
            UserDefaults.standard.set(data, forKey: Self.sessionKey)
        }
    }

    private func restoreSession() async {
        guard let data = UserDefaults.standard.data(forKey: Self.sessionKey),
              let p = try? JSONDecoder().decode(Preset.self, from: data) else { return }
        await apply(p)
    }
}

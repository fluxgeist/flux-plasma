import SwiftUI
import Foundation
import Combine
import AudioToolbox

/// Connects the shared controls to the plugin's parameters, so AUM sees every change
/// (MIDI mapping, automation, saving with the session).
@MainActor
final class KleinPluginModel: KleinControlling {
    @Published var values: [Float]
    @Published var momentary: [Bool] = [false, false, false]
    /// Process in the Klein Bottle app (with your effects) whenever it's running.
    @Published var useApp: Bool
    let bridge = BridgeStatus(role: "plugin")
    /// The app's effect chains (names and bypass), shown in each loop.
    @Published var listing = ChainListing()
    /// Shown when every way of opening the app was blocked.
    @Published var openNote = ""
    /// Set by the view controller: the non-SwiftUI ways of opening the app.
    var openFallback: ((URL, @escaping (Bool) -> Void) -> Void)?
    let au: KleinCoreAU
    private let knobSync = KnobSync()
    private var timer: AnyCancellable?
    private var tick = 0

    init(au: KleinCoreAU) {
        self.au = au
        self.values = (0..<P.count).map { au.dsp.params[$0] }
        self.useApp = au.dsp.useApp > 0.5
        bridge.pluginWantsApp = { [weak self] in self?.useApp ?? true }

        knobSync.start(values: values, otherAlive: BridgeMemory.shared?.appAlive ?? false,
                       apply: applyRemote)

        // Follow changes made by AUM (MIDI, automation, loading a session) and by the app
        timer = Timer.publish(every: 1.0 / 20, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.sync() }
    }

    /// While the app is processing, show its levels; otherwise our own.
    func meter(_ i: Int) -> Float {
        if useApp, let mem = BridgeMemory.shared, mem.appServing { return mem.meter(i) }
        return au.dsp.meters[i]
    }

    func setUseApp(_ on: Bool) {
        useApp = on
        au.dsp.useApp = on ? 1 : 0
    }

    /// A knob changed in the app: apply it here without publishing it back.
    private func applyRemote(_ i: Int, _ v: Float) {
        values[i] = v
        if let p = param(i) { p.setValue(v, originator: nil) } else { au.dsp.params[i] = v }
    }

    private func sync() {
        knobSync.poll(values: values, apply: applyRemote,
                      ping: { [weak self] in self?.au.dsp.params[P.ping] += 1 },
                      reset: { [weak self] in self?.au.dsp.params[P.reset] += 1 })

        // Changes AUM made (MIDI, automation): show them and pass them on to the app
        var v = values
        var changed: [Int] = []
        for i in P.persistent where v[i] != au.dsp.params[i] {
            v[i] = au.dsp.params[i]
            changed.append(i)
        }
        if !changed.isEmpty {
            values = v
            for i in changed { knobSync.publish(i, v[i]) }
        }
        let u = au.dsp.useApp > 0.5
        if u != useApp { useApp = u }

        // The app's effect list, twice a second
        tick &+= 1
        if tick % 10 == 0, let l = ChainListing.read(), l != listing { listing = l }
    }

    // MARK: Opening the app

    func effectURL(loop: Int, id: UUID) -> URL {
        URL(string: "\(KleinGroup.urlScheme)://effect?loop=\(loop)&id=\(id.uuidString)")!
    }

    func addURL(loop: Int) -> URL {
        URL(string: "\(KleinGroup.urlScheme)://add?loop=\(loop)")!
    }

    /// SwiftUI's openURL didn't work: try the view controller's workarounds.
    func openWithFallbacks(_ url: URL) {
        guard let openFallback else { failedToOpen(); return }
        openFallback(url) { [weak self] ok in
            Task { @MainActor in
                if ok { self?.openNote = "" } else { self?.failedToOpen() }
            }
        }
    }

    private func failedToOpen() {
        openNote = "iOS blocked opening the app from here. Switch to Flux Plasma yourself."
    }

    private func param(_ address: Int) -> AUParameter? {
        au.parameterTree?.parameter(withAddress: AUParameterAddress(address))
    }

    func set(_ i: Int, _ v: Float) {
        values[i] = v
        if let p = param(i) { p.setValue(v, originator: nil) } else { au.dsp.params[i] = v }
        knobSync.publish(i, v)
    }

    func ping() {
        if let p = param(KleinCoreAU.pingAddress) {
            p.setValue(1, originator: nil)
            p.setValue(0, originator: nil)
        } else {
            au.dsp.params[P.ping] += 1
        }
        knobSync.publishPing()
    }

    func panic() {
        if let p = param(KleinCoreAU.panicAddress) {
            p.setValue(1, originator: nil)
            p.setValue(0, originator: nil)
        }
        for from in 0..<3 { for to in 0..<3 { set(P.fb(from, to), 0) } }
        knobSync.publishReset()
    }
}

struct KleinPluginView: View {
    @ObservedObject var model: KleinPluginModel
    @Environment(\.openURL) var openURL
    @State var readout: String?

    var body: some View {
        GeometryReader { geo in
        let k = CornerFit.scale(screen: geo.size)
        ZStack {
            Color.kbBackground.ignoresSafeArea()

            // The circle takes the full height; everything else lives in the corners beside it
            DeckFit {
                CircleDeck(model: model,
                           effects: model.useApp ? chips : [[], [], []],
                           effectNote: model.useApp ? nil : "SEND %L → AUM → RETURN %L",
                           onOpenEffect: { loop, id in open(model.effectURL(loop: loop, id: id)) },
                           onAddEffect: { loop in open(model.addURL(loop: loop)) },
                           readout: $readout)
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 8) {
                Text("FLUX PLASMA")
                    .font(.system(size: 18, weight: .black, design: .monospaced))
                BridgeBadge(status: model.bridge)
                    .frame(width: 230, alignment: .leading)
                DeckReadout(text: readout)
                if !model.openNote.isEmpty {
                    Text(model.openNote)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(width: 230, alignment: .leading)
                        .onTapGesture { model.openNote = "" }
                }
            }
            .scaleEffect(k, anchor: .topLeading)
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Toggle("Process in app", isOn: Binding(
                get: { model.useApp },
                set: { model.setUseApp($0) }))
            .fixedSize()
            .font(.caption)
            .scaleEffect(k, anchor: .topTrailing)
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)

            DeckOutputPanel(model: model)
                .scaleEffect(k, anchor: .bottomLeading)
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            DeckGlobalPanel(model: model)
                .scaleEffect(k, anchor: .bottomTrailing)
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        }
        .preferredColorScheme(.dark)
    }

    /// The app's effect chains, as published through the App Group.
    private var chips: [[EffectChip]] {
        model.listing.loops.map { entries in
            entries.map { EffectChip(id: $0.id, name: $0.name, bypassed: $0.bypassed) }
        }
    }

    /// Workaround 1: SwiftUI's own openURL. If iOS refuses, the model tries the others.
    private func open(_ url: URL) {
        let model = self.model
        openURL(url) { accepted in
            if !accepted {
                Task { @MainActor in model.openWithFallbacks(url) }
            }
        }
    }
}

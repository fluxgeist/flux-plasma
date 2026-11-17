import SwiftUI
import AVFoundation
import CoreAudioKit

struct SlotChoice: Identifiable { let id: Int }

// MARK: - Main screen

struct ContentView: View {
    @StateObject private var host = KleinHost()
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickerSlot: SlotChoice?
    @State private var showSave = false
    @State private var presetName = ""
    @State private var readout: String?
    /// "deck" = the touch deck, "led" = the LED controller simulation.
    @AppStorage("kb.layout") private var layout = "deck"
    @AppStorage("kb.ledDensity") private var ledDensity = 144
    @AppStorage("kb.ledDiffuser") private var ledDiffuser = 0.5

    var body: some View {
        GeometryReader { geo in
        let k = CornerFit.scale(screen: geo.size)
        ZStack {
            Color.kbBackground.ignoresSafeArea()

            // The circle takes the full height; everything else lives in the corners beside it
            if layout == "led" {
                AppLEDDeck(host: host, chains: host.chainHost, readout: $readout,
                           density: LEDSim.Density(rawValue: ledDensity) ?? .dots144,
                           diffuser: ledDiffuser) { loop in
                    pickerSlot = SlotChoice(id: loop)
                }
                .padding(.vertical, 4)
            } else {
                AppDeck(host: host, chains: host.chainHost, readout: $readout) { loop in
                    pickerSlot = SlotChoice(id: loop)
                }
                .padding(.vertical, 4)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("FLUX PLASMA")
                    .font(.system(size: 20, weight: .black, design: .monospaced))
                BridgeBadge(status: host.bridge)
                    .frame(width: 230, alignment: .leading)
                DeckReadout(text: readout)
                StatusLine(host: host, chains: host.chainHost)
                    .frame(width: 230, alignment: .leading)
            }
            .scaleEffect(k, anchor: .topLeading)
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            VStack(alignment: .trailing, spacing: 14) {
                TopButtons(host: host) {
                    presetName = ""
                    showSave = true
                }
                LayoutPanel(layout: $layout, density: $ledDensity, diffuser: $ledDiffuser,
                            sizeNote: sizeNote(geo.size))
            }
            .scaleEffect(k, anchor: .topTrailing)
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)

            DeckOutputPanel(model: host)
                .scaleEffect(k, anchor: .bottomLeading)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            DeckGlobalPanel(model: host)
                .scaleEffect(k, anchor: .bottomTrailing)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)

            PluginWindowsLayer(chains: host.chainHost)
        }
        }
        .preferredColorScheme(.dark)
        .task { await host.start() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { host.resumeAudio() } else { host.saveSession() }
        }
        .onOpenURL { url in
            if let loop = host.handle(url: url) { pickerSlot = SlotChoice(id: loop) }
        }
        .sheet(item: $pickerSlot) { choice in
            EffectPicker(chains: host.chainHost, loop: choice.id) { pickerSlot = nil }
        }
        .alert("Save preset", isPresented: $showSave) {
            TextField("Name", text: $presetName)
            Button("Save") { host.savePreset(named: presetName) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

extension ContentView {
    /// Whether the LED controller shows at its true 19 cm, or how much smaller.
    func sizeNote(_ screen: CGSize) -> String {
        let room = min(screen.width, screen.height - 8)
        let want = LEDSim.trueSidePoints
        return want <= room + 0.5 ? "True size · 19 cm" : String(format: "Shown at %.0f%% of 19 cm", room / want * 100)
    }
}

/// The LED controller simulation, at true physical size, driving the same engine and chains.
struct AppLEDDeck: View {
    @ObservedObject var host: KleinHost
    @ObservedObject var chains: ChainHost
    @Binding var readout: String?
    let density: LEDSim.Density
    let diffuser: Double
    let onAdd: (Int) -> Void

    var body: some View {
        let effects = chains.chains.map { items in
            items.map { EffectChip(id: $0.id, name: $0.name, bypassed: $0.bypassed) }
        }
        TrueSizeFit {
            LEDDeck(model: host, effects: effects,
                    onOpenEffect: { loop, id in chains.openWindow(loop: loop, id: id) },
                    onAddEffect: onAdd,
                    actions: EffectActions(
                        bypass: { loop, id in chains.toggleBypass(loop: loop, id: id) },
                        move: { loop, id, d in chains.moveEffect(loop: loop, id: id, by: d) },
                        remove: { loop, id in chains.removeEffect(loop: loop, id: id) }),
                    readout: $readout,
                    density: density,
                    diffuser: diffuser)
        }
    }
}

/// Top-right: switch between the touch deck and the LED controller, and the LED settings.
struct LayoutPanel: View {
    @Binding var layout: String
    @Binding var density: Int
    @Binding var diffuser: Double
    let sizeNote: String

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Picker("Layout", selection: $layout) {
                Text("Deck").tag("deck")
                Text("LED").tag("led")
            }
            .pickerStyle(.segmented)
            if layout == "led" {
                Picker("LEDs", selection: $density) {
                    Text("144").tag(144)
                    Text("COB").tag(180)
                    Text("Side").tag(1)
                    Text("Crack").tag(2)
                }
                .pickerStyle(.segmented)
                VStack(alignment: .leading, spacing: 2) {
                    Text("DIFFUSER")
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(.secondary)
                    Slider(value: $diffuser, in: 0...1)
                }
                Text(sizeNote)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 200)
    }
}

/// The circular deck, with this app's effect chains on the EFFECTS ring.
struct AppDeck: View {
    @ObservedObject var host: KleinHost
    @ObservedObject var chains: ChainHost
    @Binding var readout: String?
    let onAdd: (Int) -> Void

    var body: some View {
        let effects = chains.chains.map { items in
            items.map { EffectChip(id: $0.id, name: $0.name, bypassed: $0.bypassed) }
        }
        DeckFit {
            CircleDeck(model: host, effects: effects,
                       onOpenEffect: { loop, id in chains.openWindow(loop: loop, id: id) },
                       onAddEffect: onAdd,
                       actions: EffectActions(
                        bypass: { loop, id in chains.toggleBypass(loop: loop, id: id) },
                        move: { loop, id, d in chains.moveEffect(loop: loop, id: id, by: d) },
                        remove: { loop, id in chains.removeEffect(loop: loop, id: id) }),
                       readout: $readout,
                       calm: !chains.windows.isEmpty)
        }
    }
}

struct StatusLine: View {
    @ObservedObject var host: KleinHost
    @ObservedObject var chains: ChainHost

    var body: some View {
        let text = [host.status, chains.status].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        if !text.isEmpty {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .onTapGesture {
                    host.status = ""
                    chains.status = ""
                }
        }
    }
}

// MARK: - Top-right corner: buffer, Open AUM, presets

struct TopButtons: View {
    @ObservedObject var host: KleinHost
    let onSave: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Button { host.openAUM() } label: {
                Label("Open AUM", systemImage: "arrow.up.forward.app")
            }
            Menu {
                Button("Save current setup…", action: onSave)
                if !host.presets.isEmpty {
                    Section("Load") {
                        ForEach(host.presets) { p in
                            Button(p.name) { Task { await host.apply(p) } }
                        }
                    }
                    Menu("Delete") {
                        ForEach(host.presets) { p in
                            Button(p.name, role: .destructive) { host.deletePreset(p) }
                        }
                    }
                }
                Divider()
                Button("Reset all controls") { host.resetKnobs() }
            } label: {
                Label("Presets", systemImage: "square.stack")
            }
            Menu {
                Picker("Buffer", selection: Binding(
                    get: { host.bufferFrames },
                    set: { host.setBuffer($0) })) {
                        ForEach([64, 128, 256, 512, 1024], id: \.self) { Text("\($0) frames").tag($0) }
                    }
                Text(host.latencyText)
            } label: {
                Label("Buffer \(host.bufferFrames)", systemImage: "waveform.path")
            }
        }
        .buttonStyle(.bordered)
    }
}

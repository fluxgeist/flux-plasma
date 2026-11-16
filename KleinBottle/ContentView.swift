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

    var body: some View {
        GeometryReader { geo in
        let k = CornerFit.scale(screen: geo.size)
        ZStack {
            Color.kbBackground.ignoresSafeArea()

            // The circle takes the full height; everything else lives in the corners beside it
            AppDeck(host: host, chains: host.chainHost, readout: $readout) { loop in
                pickerSlot = SlotChoice(id: loop)
            }
            .padding(.vertical, 4)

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

            TopButtons(host: host) {
                presetName = ""
                showSave = true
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

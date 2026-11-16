import SwiftUI
import Foundation
import Combine
import AVFoundation
import AudioToolbox
import CoreAudioKit
import UIKit

// The standalone app's effect chains: loading effects into the loops,
// the chains, the floating windows, and saving all of it.

nonisolated struct SlotPreset: Codable {
    var type: UInt32
    var subType: UInt32
    var manufacturer: UInt32
    var name: String
    var state: Data?
    var bypassed: Bool?
}

/// An effect you can add: an AUv3, or an old Inter-App Audio app.
struct EffectEntry: Identifiable, Hashable {
    let name: String
    let manufacturerName: String
    let desc: AudioComponentDescription
    let isIAA: Bool
    /// The plugin's app icon, when the system has one.
    var icon: UIImage? = nil
    var id: String { "\(desc.componentType)-\(desc.componentSubType)-\(desc.componentManufacturer)" }
    static func == (a: EffectEntry, b: EffectEntry) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// One effect inside a loop's chain.
struct ChainItem: Identifiable {
    let id = UUID()
    let name: String
    let manufacturer: String
    let desc: AudioComponentDescription
    /// A modern plug-in (AUv3 or v2). Nil for an Inter-App Audio app.
    let au: AUAudioUnit?
    let renderer: SlotRenderer
    var bypassed = false
    /// Inter-App Audio: the app to switch to for its controls.
    var appURL: URL? = nil
    /// Inter-App Audio: the old-style unit itself.
    var iaa: IAAUnit? = nil

    func release() {
        au?.deallocateRenderResources()
        iaa?.dispose()
    }
}

/// An Inter-App Audio effect, opened the old way (like AUM does): the modern loader refuses these.
/// Our audio goes in through a render callback and comes back from AudioUnitRender.
nonisolated final class IAAUnit: @unchecked Sendable {
    struct Failure: LocalizedError {
        let step: String, status: OSStatus
        var errorDescription: String? { "\(step) failed (error \(status))" }
    }

    let unit: AudioUnit
    /// The loop's input for this slot (the renderer's buffers), read by the callback.
    var inL: UnsafeMutablePointer<Float>?
    var inR: UnsafeMutablePointer<Float>?
    private(set) var appURL: URL?
    private var disposed = false

    /// Blocks while the effect's app starts in the background, so call it off the main thread.
    init(desc: AudioComponentDescription, sampleRate: Double, maxFrames: Int) throws {
        var d = desc
        guard let comp = AudioComponentFindNext(nil, &d) else { throw Failure(step: "Finding the app", status: -1) }
        var u: AudioUnit?
        var st = AudioComponentInstanceNew(comp, &u)
        guard st == noErr, let made = u else { throw Failure(step: "Opening the app", status: st) }
        unit = made

        guard let f = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw Failure(step: "Audio format", status: -1)
        }
        var asbd = f.streamDescription.pointee
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, asbdSize)
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &asbd, asbdSize)
        var mf = UInt32(maxFrames)
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &mf, UInt32(MemoryLayout<UInt32>.size))
        var cb = AURenderCallbackStruct(inputProc: IAAUnit.inputProc,
                                        inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                             &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        st = AudioUnitInitialize(unit)
        guard st == noErr else {
            AudioComponentInstanceDispose(unit)
            disposed = true
            throw Failure(step: "Starting the app", status: st)
        }
        // The app's own address, to switch to it for its controls
        var cfURL: Unmanaged<CFURL>?
        var size = UInt32(MemoryLayout<Unmanaged<CFURL>?>.size)
        if AudioUnitGetProperty(unit, kAudioUnitProperty_PeerURL, kAudioUnitScope_Global, 0, &cfURL, &size) == noErr,
           let url = cfURL?.takeRetainedValue() {
            appURL = url as URL
        }
    }

    /// Audio thread: ask the effect for processed audio.
    var renderBlock: AURenderBlock {
        let u = unit
        return { flags, ts, frames, _, abl, _ in
            AudioUnitRender(u, flags, ts, 0, frames, abl)
        }
    }

    /// Audio thread: the effect asks for its input; hand it this slot's input buffers.
    static let inputProc: AURenderCallback = { refCon, _, _, _, frames, ioData in
        let me = Unmanaged<IAAUnit>.fromOpaque(refCon).takeUnretainedValue()
        guard let ioData, let l = me.inL, let r = me.inR else { return noErr }
        let list = UnsafeMutableAudioBufferListPointer(ioData)
        let bytes = Int(frames) * MemoryLayout<Float>.size
        for c in 0..<list.count {
            let src = c == 0 ? l : r
            if let d = list[c].mData {
                d.copyMemory(from: src, byteCount: min(bytes, Int(list[c].mDataByteSize) > 0 ? Int(list[c].mDataByteSize) : bytes))
            } else {
                list[c].mData = UnsafeMutableRawPointer(src)
                list[c].mDataByteSize = UInt32(bytes)
            }
        }
        return noErr
    }

    func dispose() {
        guard !disposed else { return }
        disposed = true
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    deinit { dispose() }
}

/// A floating plugin window, like AUM's.
struct PluginWindow: Identifiable {
    let id: UUID          // same as the ChainItem's id
    let title: String
    let tint: Color
    let vc: UIViewController
    var origin: CGPoint
    var size: CGSize
}

@MainActor
final class ChainHost: ObservableObject {
    @Published var effects: [EffectEntry] = []
    @Published var chains: [[ChainItem]] = [[], [], []]
    @Published var windows: [PluginWindow] = []
    @Published var status = ""

    /// Set once the Klein engine exists.
    var dsp: KleinDSP?
    /// Called after every change to the chains (the plugin uses it to keep its saved state fresh).
    var onChange: (() -> Void)?

    private var registrations: AnyCancellable?

    init() {
        refreshEffects()

        registrations = NotificationCenter.default
            .publisher(for: AVAudioUnitComponentManager.registrationsChangedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshEffects() }
    }

    func refreshEffects() {
        let flux = fourCC("Flux")
        var list: [EffectEntry] = AVAudioUnitComponentManager.shared().components { c, _ in
            (c.typeName == AVAudioUnitTypeEffect || c.typeName == AVAudioUnitTypeMusicEffect)
            && c.audioComponentDescription.componentManufacturer != flux
        }
        .map { c in
            let e = EffectEntry(name: c.name, manufacturerName: c.manufacturerName,
                                desc: c.audioComponentDescription, isIAA: false)
            var withIcon = e
            withIcon.icon = Self.icon(for: e.id) { c.icon }
            return withIcon
        }
        // Inter-App Audio effects: Apple's list above hides them, so ask the system directly (like AUM).
        let known = Set(list.map(\.id))
        list += Self.findIAA().filter { !known.contains($0.id) }
        effects = list.sorted {
            let m = $0.manufacturerName.localizedCaseInsensitiveCompare($1.manufacturerName)
            return m != .orderedSame ? m == .orderedAscending
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// The old lookup: every registered component of the IAA effect types.
    static func findIAA() -> [EffectEntry] {
        var out: [EffectEntry] = []
        for type in [fourCC("aurx"), fourCC("aurm")] {
            var want = AudioComponentDescription(componentType: type, componentSubType: 0,
                                                 componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
            var comp = AudioComponentFindNext(nil, &want)
            while let c = comp {
                var d = AudioComponentDescription()
                AudioComponentGetDescription(c, &d)
                var cfName: Unmanaged<CFString>?
                AudioComponentCopyName(c, &cfName)
                let full = cfName?.takeRetainedValue() as String? ?? "Unknown"
                // Names come as "Maker: Name"
                let parts = full.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                let maker = parts.count == 2 ? parts[0] : "Inter-App Audio"
                let name = parts.count == 2 ? parts[1] : full
                var e = EffectEntry(name: name, manufacturerName: maker, desc: d, isIAA: true)
                e.icon = icon(for: e.id) { AudioComponentCopyIcon(c) }
                out.append(e)
                comp = AudioComponentFindNext(c, &want)
            }
        }
        return out
    }

    /// Icons are looked up once and kept.
    private static var iconCache: [String: UIImage] = [:]
    static func icon(for id: String, _ load: () -> UIImage?) -> UIImage? {
        if let i = iconCache[id] { return i }
        let i = load()
        if let i { iconCache[id] = i }
        return i
    }

    static func isIAA(_ d: AudioComponentDescription) -> Bool {
        d.componentType == fourCC("aurx") || d.componentType == fourCC("aurm")
    }

    // MARK: Building and changing chains

    private func makeItem(_ fx: EffectEntry, state: [String: Any]?, bypassed: Bool = false) async -> ChainItem? {
        guard let dsp else { return nil }
        do {
            if fx.isIAA {
                // Old-style loading; it waits for the effect's app to start, so not on the main thread.
                let desc = fx.desc, sr = Double(dsp.sampleRate)
                let unit = try await Task.detached(priority: .userInitiated) {
                    try IAAUnit(desc: desc, sampleRate: sr, maxFrames: KleinDSP.maxFrames)
                }.value
                let renderer = dsp.makeRenderer(renderBlock: unit.renderBlock, channels: 2)
                unit.inL = renderer.inL
                unit.inR = renderer.inR
                renderer.bypassed = bypassed
                return ChainItem(name: fx.name, manufacturer: fx.manufacturerName, desc: fx.desc, au: nil,
                                 renderer: renderer, bypassed: bypassed, appURL: unit.appURL, iaa: unit)
            }
            let au = try await AUAudioUnit.instantiate(with: fx.desc, options: .loadOutOfProcess)
            let ch = configureBusses(au, sampleRate: Double(dsp.sampleRate))
            au.maximumFramesToRender = AUAudioFrameCount(KleinDSP.maxFrames)
            // Tempo and play state: AUM's while bridged, so synced loops and triggers work
            au.musicalContextBlock = dsp.transport.musicalContextBlock()
            au.transportStateBlock = dsp.transport.transportStateBlock()
            try au.allocateRenderResources()
            if let state { au.fullState = state }
            let renderer = dsp.makeRenderer(renderBlock: au.renderBlock, channels: ch)
            renderer.bypassed = bypassed
            return ChainItem(name: fx.name, manufacturer: fx.manufacturerName,
                             desc: fx.desc, au: au,
                             renderer: renderer, bypassed: bypassed)
        } catch {
            status = "Couldn't load \(fx.name): \(error.localizedDescription)"
            return nil
        }
    }

    private func configureBusses(_ au: AUAudioUnit, sampleRate: Double) -> Int {
        for ch in [2, 1] {
            guard let f = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                        channels: AVAudioChannelCount(ch)) else { continue }
            do {
                if au.inputBusses.count > 0 { try au.inputBusses[0].setFormat(f) }
                if au.outputBusses.count > 0 { try au.outputBusses[0].setFormat(f) }
                return ch
            } catch {
                continue
            }
        }
        return 2
    }

    /// Hands a loop's chain to the audio thread. No pause needed: the swap is lock-protected.
    private func commit(_ loop: Int) {
        dsp?.setChain(loop, chains[loop].map { $0.renderer })
        onChange?()
    }

    func addEffect(_ comp: EffectEntry, loop: Int) async {
        status = "Loading \(comp.name)…"
        guard let item = await makeItem(comp, state: nil) else { return }
        chains[loop].append(item)
        commit(loop)
        status = ""
        openWindow(loop: loop, id: item.id)
    }

    func removeEffect(loop: Int, id: UUID) {
        guard let idx = chains[loop].firstIndex(where: { $0.id == id }) else { return }
        closeWindow(id)
        let item = chains[loop].remove(at: idx)
        commit(loop)
        item.release()
    }

    func moveEffect(loop: Int, id: UUID, by delta: Int) {
        guard let idx = chains[loop].firstIndex(where: { $0.id == id }) else { return }
        let target = idx + delta
        guard chains[loop].indices.contains(target) else { return }
        chains[loop].swapAt(idx, target)
        commit(loop)
    }

    func toggleBypass(loop: Int, id: UUID) {
        guard let idx = chains[loop].firstIndex(where: { $0.id == id }) else { return }
        chains[loop][idx].bypassed.toggle()
        chains[loop][idx].renderer.bypassed = chains[loop][idx].bypassed
        onChange?()
    }

    func clearAll() {
        for loop in 0..<3 { replaceChain(loop, with: []) }
    }

    private func replaceChain(_ loop: Int, with items: [ChainItem]) {
        let old = chains[loop]
        for item in old { closeWindow(item.id) }
        chains[loop] = items
        commit(loop)
        for item in old { item.release() }
    }

    // MARK: Saving and loading

    func snapshot() -> [[SlotPreset]] {
        chains.map { items in
            items.map { item in
                var data: Data?
                if let st = item.au?.fullState {
                    data = try? PropertyListSerialization.data(fromPropertyList: st, format: .binary, options: 0)
                }
                return SlotPreset(type: item.desc.componentType, subType: item.desc.componentSubType,
                                  manufacturer: item.desc.componentManufacturer,
                                  name: item.name, state: data, bypassed: item.bypassed)
            }
        }
    }

    func snapshotData() -> Data? {
        try? JSONEncoder().encode(snapshot())
    }

    /// Rebuilds all three chains. Returns the names of plugins that aren't installed.
    @discardableResult
    func restore(_ wanted: [[SlotPreset]]) async -> [String] {
        var wanted = wanted
        while wanted.count < 3 { wanted.append([]) }
        var missing: [String] = []
        for loop in 0..<3 {
            var items: [ChainItem] = []
            for sp in wanted[loop] {
                let d = AudioComponentDescription(componentType: sp.type, componentSubType: sp.subType,
                                                  componentManufacturer: sp.manufacturer,
                                                  componentFlags: 0, componentFlagsMask: 0)
                let comp: EffectEntry
                if Self.isIAA(d) {
                    guard let f = Self.findIAA().first(where: { $0.desc.componentSubType == d.componentSubType
                                                                 && $0.desc.componentManufacturer == d.componentManufacturer
                                                                 && $0.desc.componentType == d.componentType }) else {
                        missing.append(sp.name); continue
                    }
                    comp = f
                } else {
                    guard let c = AVAudioUnitComponentManager.shared().components(matching: d).first else {
                        missing.append(sp.name); continue
                    }
                    comp = EffectEntry(name: c.name, manufacturerName: c.manufacturerName,
                                       desc: c.audioComponentDescription, isIAA: false)
                }
                var state: [String: Any]?
                if let data = sp.state {
                    state = (try? PropertyListSerialization.propertyList(from: data, options: PropertyListSerialization.ReadOptions(), format: nil)) as? [String: Any]
                }
                if let item = await makeItem(comp, state: state, bypassed: sp.bypassed ?? false) {
                    items.append(item)
                }
            }
            replaceChain(loop, with: items)
        }
        if !missing.isEmpty { status = "Missing plugins: \(missing.joined(separator: ", "))" }
        return missing
    }

    func restore(data: Data) async {
        guard let wanted = try? JSONDecoder().decode([[SlotPreset]].self, from: data) else { return }
        await restore(wanted)
    }

    // MARK: Floating windows

    func openWindow(loop: Int, id: UUID) {
        if windows.contains(where: { $0.id == id }) {
            focusWindow(id)
            return
        }
        guard let item = chains[loop].first(where: { $0.id == id }) else { return }
        // Inter-App Audio apps have no plugin window: jump to the app itself.
        if let url = item.appURL {
            UIApplication.shared.open(url)
            return
        }
        guard let au = item.au else {
            status = "\(item.name): switch to its app to change its settings."
            return
        }
        let title = "\(loopNames[loop]) · \(item.name)"
        let tint = loopColors[loop]
        au.requestViewController { vc in
            Task { @MainActor in
                guard let vc else {
                    self.status = "\(item.name) has no interface."
                    return
                }
                var size = vc.preferredContentSize
                if size.width < 120 || size.height < 120 { size = CGSize(width: 560, height: 380) }
                size.width = min(size.width, 1000)
                size.height = min(size.height, 700)
                let offset = CGFloat(self.windows.count % 6) * 32
                self.windows.append(PluginWindow(id: id, title: title, tint: tint, vc: vc,
                                                 origin: CGPoint(x: 60 + offset, y: 90 + offset),
                                                 size: size))
            }
        }
    }

    func closeWindow(_ id: UUID) {
        windows.removeAll { $0.id == id }
    }

    func focusWindow(_ id: UUID) {
        guard let idx = windows.firstIndex(where: { $0.id == id }), idx != windows.count - 1 else { return }
        let w = windows.remove(at: idx)
        windows.append(w)
    }

    func moveWindow(_ id: UUID, to origin: CGPoint) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].origin = CGPoint(x: max(-200, origin.x), y: max(0, origin.y))
    }

    func resizeWindow(_ id: UUID, to size: CGSize) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].size = CGSize(width: max(240, size.width), height: max(160, size.height))
    }
}

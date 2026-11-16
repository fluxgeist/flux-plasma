import SwiftUI
import Foundation
import Combine
import AVFoundation
import UIKit

// The standalone app's effect chain views.

/// All open plugin windows, stacked (last one on top). Put it on top of the screen.
struct PluginWindowsLayer: View {
    @ObservedObject var chains: ChainHost

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(chains.windows) { w in
                FloatingPluginWindow(chains: chains, window: w)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct FloatingPluginWindow: View {
    @ObservedObject var chains: ChainHost
    let window: PluginWindow
    @State var moveStart: CGPoint?
    @State var sizeStart: CGSize?

    var body: some View {
        VStack(spacing: 0) {
            // Title bar: drag to move
            HStack(spacing: 8) {
                Circle().fill(window.tint).frame(width: 8, height: 8)
                Text(window.title)
                    .font(.caption.bold())
                    .lineLimit(1)
                Spacer()
                Button { chains.closeWindow(window.id) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .frame(width: window.size.width, height: 34)
            .background(Color.kbPanel)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { g in
                        let start = moveStart ?? window.origin
                        if moveStart == nil {
                            moveStart = window.origin
                            chains.focusWindow(window.id)
                        }
                        chains.moveWindow(window.id, to: CGPoint(x: start.x + g.translation.width,
                                                                 y: start.y + g.translation.height))
                    }
                    .onEnded { _ in moveStart = nil }
            )

            PluginView(vc: window.vc)
                .frame(width: window.size.width, height: window.size.height)
                .clipped()
        }
        .background(Color.black)
        .overlay(alignment: .bottomTrailing) {
            // Corner handle: drag to resize
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption.bold())
                .padding(8)
                .background(Circle().fill(Color.kbPanel.opacity(0.9)))
                .padding(4)
                .gesture(
                    DragGesture(coordinateSpace: .global)
                        .onChanged { g in
                            let start = sizeStart ?? window.size
                            if sizeStart == nil {
                                sizeStart = window.size
                                chains.focusWindow(window.id)
                            }
                            chains.resizeWindow(window.id, to: CGSize(width: start.width + g.translation.width,
                                                                      height: start.height + g.translation.height))
                        }
                        .onEnded { _ in sizeStart = nil }
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(window.tint.opacity(0.6), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 18)
        .offset(x: window.origin.x, y: window.origin.y)
    }
}

/// The list of installed effects. The app shows it in a sheet, the plugin as an overlay card.
struct EffectPicker: View {
    @ObservedObject var chains: ChainHost
    let loop: Int
    let onClose: () -> Void
    @State private var search = ""

    /// Effects grouped by developer; both sorted by name (the list arrives sorted).
    private var groups: [(maker: String, items: [EffectEntry])] {
        let q = search.trimmingCharacters(in: .whitespaces)
        var out: [(maker: String, items: [EffectEntry])] = []
        for c in chains.effects {
            if !q.isEmpty && !c.name.localizedCaseInsensitiveContains(q)
                && !c.manufacturerName.localizedCaseInsensitiveContains(q) { continue }
            let maker = c.manufacturerName.isEmpty ? "Unknown" : c.manufacturerName
            if let last = out.indices.last, out[last].maker.caseInsensitiveCompare(maker) == .orderedSame {
                out[last].items.append(c)
            } else {
                out.append((maker, [c]))
            }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            List {
                if chains.effects.isEmpty {
                    Text("No effects found.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(groups, id: \.maker) { g in
                    Section(g.maker) {
                        ForEach(g.items) { c in
                            Button {
                                Task { await chains.addEffect(c, loop: loop) }
                                onClose()
                            } label: {
                                HStack(spacing: 12) {
                                    Group {
                                        if let icon = c.icon {
                                            Image(uiImage: icon).resizable().scaledToFill()
                                        } else {
                                            Image(systemName: "waveform")
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                                .background(Color.white.opacity(0.08))
                                        }
                                    }
                                    .frame(width: 34, height: 34)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    Text(c.name)
                                    Spacer()
                                    if c.isIAA {
                                        Text("IAA").font(.caption2.weight(.bold))
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Capsule().fill(Color.white.opacity(0.12)))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .onAppear { chains.refreshEffects() }
            .searchable(text: $search, prompt: "Search effects or developers")
            .navigationTitle("Add to loop \(loopNames[loop])")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onClose)
                }
            }
        }
    }
}

struct PluginView: UIViewControllerRepresentable {
    let vc: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { vc }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

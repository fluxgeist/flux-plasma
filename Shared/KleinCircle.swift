import SwiftUI
import UIKit
import Foundation
import Combine

// The circular Klein Bottle deck, shared by the app and the plugin.
// Design space 800 × 800, all circle, centre (400, 400). Signal flows from the rim to the centre;
// each slice is one loop. Outside the loop: the send ring, then the footswitch ring.

// MARK: - Geometry

enum Deck {
    static let size = CGSize(width: 800, height: 800)
    static let c = CGPoint(x: 400, y: 400)
    static let footInner: CGFloat = 362      // footswitch ring
    static let footOuter: CGFloat = 396
    static let sendOuter: CGFloat = 356      // outer edge of the send ring
    static let rim: CGFloat = 316            // outer edge of the loop itself
    static let padRadius: CGFloat = 90
    /// How far past the deck lightning may reach.
    static let boltMargin: CGFloat = 260
    static let fxR0: CGFloat = 148         // effects ring
    static let fxR1: CGFloat = 184
    /// Slice centres in degrees (screen: 0 = right, 90 = down): A, B, C.
    static let sliceCentre: [Double] = [-30, 90, 210]
    /// Borders: A|B, B|C, C|A.
    static let borders: [Double] = [30, 150, -90]

    /// Ring bands from the rim inward, one per metered stage (see `Meter`).
    static let bands: [(r0: CGFloat, r1: CGFloat)] = [(279, 316), (231, 279), (191, 231), (141, 191), (98, 141)]

    static func pt(_ r: CGFloat, _ deg: Double) -> CGPoint {
        CGPoint(x: c.x + r * CGFloat(cos(deg * .pi / 180)), y: c.y + r * CGFloat(sin(deg * .pi / 180)))
    }
    static func polar(_ p: CGPoint) -> (r: CGFloat, deg: Double) {
        let dx = p.x - c.x, dy = p.y - c.y
        return (sqrt(dx * dx + dy * dy), atan2(Double(dy), Double(dx)) * 180 / .pi)
    }
    static func wrap(_ d: Double) -> Double {
        var x = d.truncatingRemainder(dividingBy: 360)
        if x > 180 { x -= 360 }
        if x <= -180 { x += 360 }
        return x
    }
    /// Lower half of the circle: text and values run the other way so they still read left to right.
    static func isLower(_ deg: Double) -> Bool { sin(deg * .pi / 180) > 0.001 }
    /// An arc's two ends in reading order (left end first).
    static func reading(_ a1: Double, _ a2: Double) -> (Double, Double) {
        isLower((a1 + a2) / 2) ? (max(a1, a2), min(a1, a2)) : (min(a1, a2), max(a1, a2))
    }

    static func arcPath(_ r: CGFloat, _ a1: Double, _ a2: Double) -> Path {
        var p = Path()
        let steps = max(4, Int(abs(a2 - a1) / 2))
        for k in 0...steps {
            let q = pt(r, a1 + (a2 - a1) * Double(k) / Double(steps))
            if k == 0 { p.move(to: q) } else { p.addLine(to: q) }
        }
        return p
    }

    /// A piece of a ring between two radii and two angles.
    static func segment(_ r0: CGFloat, _ r1: CGFloat, _ a1: Double, _ a2: Double) -> Path {
        return Path { q in
            let steps = max(4, Int(abs(a2 - a1) / 2))
            for k in 0...steps {
                let pt1 = pt(r1, a1 + (a2 - a1) * Double(k) / Double(steps))
                if k == 0 { q.move(to: pt1) } else { q.addLine(to: pt1) }
            }
            for k in 0...steps {
                q.addLine(to: pt(r0, a2 + (a1 - a2) * Double(k) / Double(steps)))
            }
            q.closeSubpath()
        }
    }

    /// Level → glow: 0 below -60 dBFS, 1 at full scale.
    static func glow(_ level: Float) -> Double {
        guard level > 0.001 else { return 0 }
        return min(1, max(0, (20 * log10(Double(level)) + 60) / 60))
    }
    /// Close to clipping (about -1 dBFS).
    static func hot(_ level: Float) -> Bool { level > 0.89 }
}

/// A ring segment as a SwiftUI shape, in deck coordinates (the view must be deck-sized).
struct RingSegment: Shape {
    let r0: CGFloat, r1: CGFloat, a1: Double, a2: Double
    func path(in rect: CGRect) -> Path { Deck.segment(r0, r1, a1, a2) }
}

// MARK: - Touch strips

struct Strip: Identifiable {
    let id: Int            // parameter index
    let label: String
    let r: CGFloat
    /// The value fills from `start` toward `end` (degrees).
    let start: Double
    let end: Double
    let width: CGFloat
    let format: KnobFormat
    let loop: Int
    /// Which stage's level makes it glow; for sends, the source loop's tap point.
    let stage: Int
    let isSend: Bool
    /// The fill shows 1 - value (LPF: value 1 = open, so the fill = how much is cut).
    var inverted = false

    var lo: Double { min(start, end) }
    var hi: Double { max(start, end) }
    var mid: Double { (start + end) / 2 }

    func track() -> Path { Deck.arcPath(r, start, end) }

    func fill(_ v: Float) -> Path {
        let shown = inverted ? 1 - v : v
        let f = Double(min(1, max(0.002, shown)))
        return Deck.arcPath(r, start, start + (end - start) * f)
    }

    /// How far a touch is from the strip, or nil when it's off the ends.
    func distance(to q: CGPoint) -> CGFloat? {
        let (rr, ang) = Deck.polar(q)
        let u = mid + Deck.wrap(ang - mid)
        guard u >= lo - 3, u <= hi + 3 else { return nil }
        return abs(rr - r)
    }

    func value(at q: CGPoint) -> Float {
        let u = mid + Deck.wrap(Deck.polar(q).deg - mid)
        let f = Float(min(1, max(0, (u - start) / (end - start))))
        return inverted ? 1 - f : f
    }

    // MARK: Layout

    /// A ring control that reads left to right.
    private static func ring(_ id: Int, _ label: String, r: CGFloat, _ a1: Double, _ a2: Double,
                             width: CGFloat, _ format: KnobFormat, loop: Int, stage: Int) -> Strip {
        let (s, e) = Deck.reading(a1, a2)
        return Strip(id: id, label: label, r: r, start: s, end: e, width: width, format: format,
                     loop: loop, stage: stage, isSend: false)
    }

    static func forLoop(_ i: Int) -> [Strip] {
        let t = Deck.sliceCentre[i]
        // The slice's ends in reading order, and which way "right" is in degrees
        // Caps are round: each strip stops short so its cap ends ≥ 3° inside the slice border.
        let ends = Deck.reading(t - 53, t + 53)
        let dir: Double = ends.1 > ends.0 ? 1 : -1
        // Filters pinch the spectrum: both start at the outside of the slice and cut more
        // toward the middle (where the 6/12 dB switch sits). A and C: LPF left; B: HPF left.
        let lpfOnLeft = i != 1
        let leftStart = ends.0, leftEnd = t - dir * 21
        let rightStart = ends.1, rightEnd = t + dir * 21
        let lpf = Strip(id: P.loop(i, P.lpf), label: "LPF", r: 255,
                        start: lpfOnLeft ? leftStart : rightStart, end: lpfOnLeft ? leftEnd : rightEnd,
                        width: 34, format: .lpf, loop: i, stage: Meter.filtered, isSend: false, inverted: true)
        let hpf = Strip(id: P.loop(i, P.hpf), label: "HPF", r: 255,
                        start: lpfOnLeft ? rightStart : leftStart, end: lpfOnLeft ? rightEnd : leftEnd,
                        width: 34, format: .hpf, loop: i, stage: Meter.filtered, isSend: false)
        return [
            ring(P.loop(i, P.pre), "PRE", r: 297, t + 6, t + 54, width: 28, .gain, loop: i, stage: Meter.input),
            ring(P.fb(i, i), "SELF", r: 297, t - 54, t - 6, width: 28, .fb, loop: i, stage: Meter.input),
            lpf, hpf,
            ring(P.loop(i, P.makeup), "MAKEUP", r: 211, t - 52, t + 52, width: 30, .makeup, loop: i, stage: Meter.send),
            ring(P.loop(i, P.phase), "PHASE", r: 120, t - 49, t + 5, width: 30, .phase, loop: i, stage: Meter.phase),
        ]
    }

    /// Sends: each loop's outer arc splits at its middle. Dragging from the middle toward a
    /// neighbour sends into that neighbour.
    static func sends(_ i: Int) -> [Strip] {
        let t = Deck.sliceCentre[i]
        let next = (i + 1) % 3, prev = (i + 2) % 3     // next loop sits at the larger angle
        return [
            Strip(id: P.fb(i, next), label: "→\(loopNames[next])", r: 336, start: t + 6, end: t + 54,
                  width: 30, format: .fb, loop: i, stage: Meter.phase, isSend: true),
            Strip(id: P.fb(i, prev), label: "→\(loopNames[prev])", r: 336, start: t - 6, end: t - 54,
                  width: 30, format: .fb, loop: i, stage: Meter.phase, isSend: true),
        ]
    }

    static let all: [Strip] = (0..<3).flatMap { forLoop($0) + sends($0) }
}

// MARK: - Effects shown on the EFFECTS ring

struct EffectChip: Identifiable, Equatable {
    let id: UUID
    let name: String
    let bypassed: Bool
}

/// Optional long-press actions on an effect chip (the app has them; the plugin doesn't).
struct EffectActions {
    var bypass: ((Int, UUID) -> Void)?
    var move: ((Int, UUID, Int) -> Void)?
    var remove: ((Int, UUID) -> Void)?
}

// MARK: - Tap targets that aren't strips (chips, +, switches, footswitches)

struct Hotspot: Identifiable {
    enum Kind: Hashable {
        case chip(Int, UUID), add(Int), slope(Int), invert(Int), foot(Int), mode(Int)
    }
    let kind: Kind
    let r0: CGFloat, r1: CGFloat
    let a1: Double, a2: Double
    var id: Kind { kind }
    var shape: RingSegment { RingSegment(r0: r0, r1: r1, a1: a1, a2: a2) }
    var mid: Double { (a1 + a2) / 2 }
    var rMid: CGFloat { (r0 + r1) / 2 }
    var arcLength: CGFloat { rMid * CGFloat(abs(a2 - a1) * .pi / 180) }

    func contains(_ q: CGPoint) -> Bool {
        let (r, ang) = Deck.polar(q)
        guard r >= r0 - 3, r <= r1 + 3 else { return false }
        let u = mid + Deck.wrap(ang - mid)
        return u >= min(a1, a2) - 1 && u <= max(a1, a2) + 1
    }
}

// MARK: - Multitouch

/// A plain UIKit view that reports every finger separately (SwiftUI's own gestures follow one).
final class TouchView: UIView {
    var began: ((ObjectIdentifier, CGPoint, CGSize) -> Void)?
    var moved: ((ObjectIdentifier, CGPoint, CGSize) -> Void)?
    var ended: ((ObjectIdentifier, CGPoint, CGSize, Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { began?(ObjectIdentifier(t), t.location(in: self), bounds.size) }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { moved?(ObjectIdentifier(t), t.location(in: self), bounds.size) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { ended?(ObjectIdentifier(t), t.location(in: self), bounds.size, false) }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { ended?(ObjectIdentifier(t), t.location(in: self), bounds.size, true) }
    }
}

struct MultiTouchSurface: UIViewRepresentable {
    let began: (ObjectIdentifier, CGPoint, CGSize) -> Void
    let moved: (ObjectIdentifier, CGPoint, CGSize) -> Void
    let ended: (ObjectIdentifier, CGPoint, CGSize, Bool) -> Void

    func makeUIView(context: Context) -> TouchView { TouchView(frame: .zero) }
    func updateUIView(_ v: TouchView, context: Context) {
        v.began = began
        v.moved = moved
        v.ended = ended
    }
}

/// What each finger on the deck is holding.
@MainActor
final class DeckTouches: ObservableObject {
    enum Target: Equatable { case strip(Int), pad, spot(Hotspot.Kind) }
    struct Finger {
        var target: Target
        var start: CGPoint
        var moved = false
        var longPressed = false
        var footWasOn = false
    }
    struct Menu: Identifiable {
        let id = UUID()
        let loop: Int
        let effect: UUID
        let name: String
        let bypassed: Bool
    }

    var fingers: [ObjectIdentifier: Finger] = [:]
    var timers: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// What's under a finger right now (for highlighting).
    @Published var held: [Target] = []
    @Published var menu: Menu?

    func refreshHeld() {
        let now = fingers.values.map(\.target)
        if now != held { held = now }
    }
}

// MARK: - The deck

struct CircleDeck<M: KleinControlling>: View {
    @ObservedObject var model: M
    let effects: [[EffectChip]]
    /// Shown on the EFFECTS ring instead of chips (plugin in Send/Return mode).
    var effectNote: String?
    let onOpenEffect: (Int, UUID) -> Void
    let onAddEffect: (Int) -> Void
    var actions = EffectActions()
    /// The value being touched ("A PRE  -1.2 dB"); the screen shows it beside the circle.
    var readout: Binding<String?> = .constant(nil)
    /// Lighter visuals (no wide haze or dust, fewer frames), e.g. while a plugin window is open.
    var calm = false
    @StateObject var touches = DeckTouches()

    private var hasActions: Bool { actions.bypass != nil || actions.move != nil || actions.remove != nil }

    var body: some View {
        let spots = hotspots()
        ZStack(alignment: .topLeading) {
            // Redrawn ~30 times a second so the rings can show the levels
            TimelineView(.animation(minimumInterval: calm ? 1.0 / 15 : 1.0 / 24)) { tl in
                let time = tl.date.timeIntervalSinceReferenceDate
                Canvas { ctx, _ in draw(&ctx, time) }
                    .drawingGroup()          // rendered on the graphics chip, not the main processor
                    .overlay {
                        // Lightning gets its own, larger canvas so it can strike out past the circle.
                        Canvas { ctx, _ in
                            ctx.translateBy(x: Deck.boltMargin, y: Deck.boltMargin)
                            drawLightning(&ctx, time)
                        }
                        .frame(width: Deck.size.width + 2 * Deck.boltMargin, height: Deck.size.height + 2 * Deck.boltMargin)
                        .drawingGroup()
                        .allowsHitTesting(false)
                    }
            }
            .frame(width: Deck.size.width, height: Deck.size.height)
            labels
            spotVisuals(spots)
            // One surface on top takes every finger; everything below is only drawing.
            MultiTouchSurface(
                began: { f, q, _ in began(f, q, spots) },
                moved: { f, q, _ in moved(f, q) },
                ended: { f, q, _, cancelled in ended(f, q, cancelled, spots) })
            .frame(width: Deck.size.width, height: Deck.size.height)
        }
        .frame(width: Deck.size.width, height: Deck.size.height)
        .confirmationDialog(touches.menu?.name ?? "", isPresented: Binding(
            get: { touches.menu != nil },
            set: { if !$0 { touches.menu = nil } }), titleVisibility: .visible) {
                if let m = touches.menu {
                    if let bypass = actions.bypass {
                        Button(m.bypassed ? "Turn on" : "Bypass") { bypass(m.loop, m.effect) }
                    }
                    if let move = actions.move {
                        Button("Move earlier") { move(m.loop, m.effect, -1) }
                        Button("Move later") { move(m.loop, m.effect, 1) }
                    }
                    if let remove = actions.remove {
                        Button("Remove", role: .destructive) { remove(m.loop, m.effect) }
                    }
                }
            }
    }

    // MARK: State helpers

    private func isOff(_ i: Int) -> Bool { model.values[P.loop(i, P.on)] < 0.5 }
    private var trails: Int { Int(model.values[P.trails].rounded()) }
    private func isHeld(_ t: DeckTouches.Target) -> Bool { touches.held.contains(t) }

    /// A switched-off loop always cuts its input (PRE). In NONE it also cuts everything
    /// else in the loop, including the sends to and from it.
    private func opacity(for s: Strip) -> Double {
        let none = trails == 0
        if s.isSend {
            let ends = loopsOf(send: s.id)
            return none && (isOff(ends.0) || isOff(ends.1)) ? 0.25 : 1
        }
        guard isOff(s.loop) else { return 1 }
        if s.id == P.loop(s.loop, P.pre) { return 0.25 }
        return none ? 0.25 : 1
    }

    /// A loop's share of the mix goes dim in NONE and SENDS.
    private func mixOpacity(_ i: Int) -> Double { isOff(i) && trails != 2 ? 0.25 : 1 }

    private func loopsOf(send id: Int) -> (Int, Int) {
        for from in 0..<3 { for to in 0..<3 where P.fb(from, to) == id { return (from, to) } }
        return (0, 0)
    }

    // MARK: Layout of the tap targets


    private func hotspots() -> [Hotspot] {
        var list: [Hotspot] = []
        for i in 0..<3 {
            let t = Deck.sliceCentre[i]
            // EFFECTS ring: chips from the left end, the + right after them (all within t ± 54)
            if effectNote == nil {
                let fx = i < effects.count ? effects[i] : []
                let addDeg = 16.0, gap = 2.5, span = 108.0
                let each = fx.isEmpty ? 0 : min(40, (span - addDeg - gap * Double(fx.count)) / Double(fx.count))
                let ends = Deck.reading(t - span / 2, t + span / 2)
                let dir: Double = ends.1 > ends.0 ? 1 : -1
                for (k, e) in fx.enumerated() {
                    let a1 = ends.0 + dir * Double(k) * (each + gap)
                    list.append(Hotspot(kind: .chip(i, e.id), r0: Deck.fxR0, r1: Deck.fxR1, a1: a1, a2: a1 + dir * each))
                }
                let p1 = ends.0 + dir * Double(fx.count) * (each + gap)
                list.append(Hotspot(kind: .add(i), r0: Deck.fxR0, r1: Deck.fxR1, a1: p1, a2: p1 + dir * addDeg))
            }
            // 6/12 dB between the filters (which stop at t ± 21, caps reach t ± 17)
            list.append(Hotspot(kind: .slope(i), r0: 241, r1: 269, a1: t - 9, a2: t + 9))
            // INV after PHASE (which stops at t + 5, cap reaches t + 12)
            list.append(Hotspot(kind: .invert(i), r0: 106, r1: 134, a1: t + 20, a2: t + 53))
            // Footswitch ring: the switch, then the small LATCH / MOM segment at its right end
            let fe = Deck.reading(t - 56, t + 56)
            let fd: Double = fe.1 > fe.0 ? 1 : -1
            list.append(Hotspot(kind: .foot(i), r0: Deck.footInner, r1: Deck.footOuter, a1: fe.0, a2: fe.1 - fd * 16))
            list.append(Hotspot(kind: .mode(i), r0: Deck.footInner, r1: Deck.footOuter, a1: fe.1 - fd * 13, a2: fe.1))
        }
        return list
    }

    // MARK: Touch handling (every finger on its own)

    private func hit(_ q: CGPoint, _ spots: [Hotspot]) -> DeckTouches.Target? {
        if let s = spots.first(where: { $0.contains(q) }) { return .spot(s.kind) }
        if Deck.polar(q).r <= Deck.padRadius + 4 { return .pad }
        var best: (id: Int, d: CGFloat)?
        for s in Strip.all {
            guard let d = s.distance(to: q), d <= s.width / 2 + 8 else { continue }
            if best == nil || d < best!.d { best = (s.id, d) }
        }
        return best.map { .strip($0.id) }
    }

    private func began(_ f: ObjectIdentifier, _ q: CGPoint, _ spots: [Hotspot]) {
        guard let target = hit(q, spots) else { return }
        var finger = DeckTouches.Finger(target: target, start: q)
        switch target {
        case .strip(let id):
            setStrip(id, q)
        case .pad:
            setPad(q)
        case .spot(let kind):
            switch kind {
            case .slope(let i): model.toggleValue(P.loop(i, P.slope))       // instant, on touch-down
            case .invert(let i): model.toggleValue(P.loop(i, P.invert))
            case .mode(let i): model.momentary[i].toggle()
            case .foot(let i):
                finger.footWasOn = !isOff(i)
                model.set(P.loop(i, P.on), isOff(i) ? 1 : 0)
            case .chip(let i, let id):
                if hasActions { startLongPress(f, loop: i, effect: id) }
            case .add:
                break
            }
        }
        touches.fingers[f] = finger
        touches.refreshHeld()
    }

    private func moved(_ f: ObjectIdentifier, _ q: CGPoint) {
        guard var finger = touches.fingers[f] else { return }
        if !finger.moved, hypot(q.x - finger.start.x, q.y - finger.start.y) > 14 {
            finger.moved = true
            touches.timers[f]?.cancel()
        }
        switch finger.target {
        case .strip(let id): setStrip(id, q)
        case .pad: setPad(q)
        case .spot: break
        }
        touches.fingers[f] = finger
    }

    private func ended(_ f: ObjectIdentifier, _ q: CGPoint, _ cancelled: Bool, _ spots: [Hotspot]) {
        touches.timers[f]?.cancel()
        touches.timers[f] = nil
        guard let finger = touches.fingers.removeValue(forKey: f) else { return }
        if case .spot(let kind) = finger.target {
            switch kind {
            case .foot(let i):
                if model.momentary[i] { model.set(P.loop(i, P.on), finger.footWasOn ? 1 : 0) }
            case .chip(let i, let id):
                if !cancelled, !finger.longPressed, !finger.moved { onOpenEffect(i, id) }
            case .add(let i):
                if !cancelled, spots.first(where: { $0.kind == kind })?.contains(q) == true { onAddEffect(i) }
            default:
                break
            }
        }
        touches.refreshHeld()
        if !touches.fingers.values.contains(where: { if case .spot = $0.target { return false }; return true }) {
            readout.wrappedValue = nil
        }
    }

    private func startLongPress(_ f: ObjectIdentifier, loop i: Int, effect id: UUID) {
        let fx = (i < effects.count ? effects[i] : []).first(where: { $0.id == id })
        let touches = self.touches
        touches.timers[f] = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, var finger = touches.fingers[f], !finger.moved else { return }
            finger.longPressed = true
            touches.fingers[f] = finger
            touches.menu = DeckTouches.Menu(loop: i, effect: id, name: fx?.name ?? "Effect",
                                            bypassed: fx?.bypassed ?? false)
        }
    }

    private func setStrip(_ id: Int, _ q: CGPoint) {
        guard let s = Strip.all.first(where: { $0.id == id }) else { return }
        let v = s.value(at: q)
        if v != model.values[id] { model.set(id, v) }
        let name = s.isSend ? "\(loopNames[s.loop])\(s.label)" : "\(loopNames[s.loop]) \(s.label)"
        readout.wrappedValue = "\(name)  \(s.format.text(v))"
    }

    private func setPad(_ q: CGPoint) {
        let reach = Deck.padRadius - 18
        var x = (q.x - Deck.c.x) / reach, y = (q.y - Deck.c.y) / reach
        let len = sqrt(x * x + y * y)
        if len > 1 { x /= len; y /= len }
        model.set(P.padX, Float((x + 1) / 2))
        model.set(P.padY, Float((y + 1) / 2))
        let g = Map.padGains(model.values[P.padX], model.values[P.padY])
        readout.wrappedValue = String(format: "MIX  A %.0f%% · B %.0f%% · C %.0f%%",
                                      g.0 * g.0 * 100, g.1 * g.1 * 100, g.2 * g.2 * 100)
    }

    // MARK: Drawing (rings, glow, strips, pad)

    private func draw(_ ctx: inout GraphicsContext, _ time: Double) {
        for i in 0..<3 {
            let t = Deck.sliceCentre[i]
            ctx.fill(Deck.segment(Deck.padRadius + 4, Deck.rim, t - 59, t + 59), with: .color(loopColors[i].opacity(isOff(i) ? 0.015 : 0.035)))
            ctx.fill(Deck.segment(Deck.rim + 4, Deck.sendOuter, t - 59, t + 59), with: .color(loopColors[i].opacity(0.04)))
            drawPlasma(&ctx, loop: i, time: time)
        }
        drawSendStreams(&ctx, time: time)
        for s in Strip.all {
            let o = opacity(for: s)
            let v = model.values[s.id]
            var lvl = model.meter(Meter.at(s.loop, s.stage))
            if s.isSend { lvl *= Map.fb(v) }           // what actually leaves through this send
            let style = StrokeStyle(lineWidth: s.width, lineCap: .round)
            ctx.stroke(s.track(), with: .color(Color.white.opacity(0.09 * o)), style: style)
            let base = isHeld(.strip(s.id)) ? 0.95 : 0.6
            let col = loopSilver[s.loop]
            ctx.stroke(s.fill(v), with: .color(col.opacity(min(1, base + 0.35 * Deck.glow(lvl)) * o)), style: style)
        }
        let pr = Deck.padRadius
        let padRect = CGRect(x: Deck.c.x - pr, y: Deck.c.y - pr, width: 2 * pr, height: 2 * pr)
        ctx.fill(Path(ellipseIn: padRect), with: .color(.white.opacity(isHeld(.pad) ? 0.12 : 0.06)))
        let g = Map.padGains(model.values[P.padX], model.values[P.padY])
        let gains = [g.0, g.1, g.2]
        for i in 0..<3 {
            let p = Deck.pt(60, Deck.sliceCentre[i])
            let r = 6 + 11 * CGFloat(gains[i])
            let lvl = model.meter(Meter.at(i, Meter.mix))
            let c = loopColors[i]
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                     with: .color(c.opacity((0.45 + 0.5 * Deck.glow(lvl)) * mixOpacity(i))))
        }
        let puck = puckPoint
        ctx.fill(Path(ellipseIn: CGRect(x: puck.x - 16, y: puck.y - 16, width: 32, height: 32)), with: .color(.white.opacity(0.92)))
    }

    // MARK: Texture: plasma tendrils, and lightning when a loop runs hot

    /// Free-floating, smoky strands of light wander through the slice. Their brightness follows the
    /// level of the stage under them: a loud input lights the outer part, a loud output the inner part.
    private func drawPlasma(_ ctx: inout GraphicsContext, loop i: Int, time: Double) {
        let lv = (0...5).map { model.meter(Meter.at(i, $0)) }
        let g = lv.map { Deck.glow($0) }
        let energy = g.max() ?? 0
        guard energy > 0.03 else { return }

        let t = Deck.sliceCentre[i]
        let inner = Deck.padRadius + 4, outer = Deck.rim
        let slice = Deck.segment(inner, outer, t - 59, t + 59)
        let dim = isOff(i) ? 0.35 : 1.0
        let col = loopColors[i], silver = loopSilver[i]

        // Brightness at a distance from the rim (0) to the centre (1), from the stage levels.
        var marks: [(u: Double, g: Double)] = Deck.bands.enumerated().map { stage, band in
            (u: Double((outer - (band.r0 + band.r1) / 2) / (outer - inner)), g: g[stage])
        }
        marks.append((u: 1, g: g[Meter.mix]))
        func level(_ u: Double) -> Double {
            if u <= marks[0].u { return marks[0].g }
            for k in 1..<marks.count where u <= marks[k].u {
                let a = marks[k - 1], b = marks[k]
                return a.g + (b.g - a.g) * (u - a.u) / max(0.0001, b.u - a.u)
            }
            return marks[marks.count - 1].g
        }
        func shading(_ c: Color, _ a: Double, _ p0: CGPoint, _ p1: CGPoint) -> GraphicsContext.Shading {
            let stops = stride(from: 0.0, through: 1.0, by: 0.125).map { u in
                Gradient.Stop(color: c.opacity(a * (0.05 + 0.95 * level(u))), location: CGFloat(u))
            }
            return .linearGradient(Gradient(stops: stops), startPoint: p0, endPoint: p1)
        }

        // Free strands: each is the recent trail of a point wandering through the slice.
        let strands = (0..<3).map {
            Plasma.strand(loop: i, k: $0, inner: inner + 6, outer: outer - 4, energy: energy, time: time)
        }
        // Brightness at a point: the level of the stage at that radius, faded at both ends of the strand.
        func alpha(_ q: CGPoint, _ u: Double) -> Double {
            let r = Deck.polar(q).r
            let lvl = level(Double((outer - r) / (outer - inner)))
            let taper = pow(sin(.pi * u), 0.8)
            return (0.04 + 0.96 * lvl) * taper
        }
        /// Draws a strand as short pieces, each with its own brightness, so it shades softly along its length.
        func strokeSoft(_ c: inout GraphicsContext, _ pts: [CGPoint], _ color: Color, _ a: Double, _ width: CGFloat) {
            let n = pts.count - 1
            var j = 0
            while j < n {
                let e = min(n, j + 3)
                var piece = Path()
                piece.addLines(Array(pts[j...e]))
                let mid = (j + e) / 2
                c.stroke(piece, with: .color(color.opacity(a * alpha(pts[mid], Double(mid) / Double(n)))),
                         style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                j = e
            }
        }

        ctx.drawLayer { l in
            l.clip(to: slice)
            l.opacity = dim
            l.blendMode = .plusLighter
            // Three layers of haze, from wide and faint to narrow and brighter: no hard line anywhere.
            if !calm {
                l.drawLayer { h in
                    h.addFilter(.blur(radius: 16))
                    h.blendMode = .plusLighter
                    for st in strands { strokeSoft(&h, st, col, 0.28, 22 + 26 * energy) }
                }
            }
            l.drawLayer { h in
                h.addFilter(.blur(radius: 6))
                h.blendMode = .plusLighter
                for st in strands { strokeSoft(&h, st, col, 0.32, 7 + 8 * energy) }
            }
            l.drawLayer { h in
                h.addFilter(.blur(radius: 1.5))
                h.blendMode = .plusLighter
                for st in strands { strokeSoft(&h, st, silver, 0.3, 1.2 + 1.0 * energy) }
            }
            // Dust drifting around the strands
            let dframe = Int(time * 10)
            for (k, st) in strands.enumerated() where !calm {
                for (j, q) in st.enumerated() where j % 2 == 0 {
                    let a = alpha(q, Double(j) / Double(st.count - 1))
                    guard a > 0.05 else { continue }
                    for d in 0..<2 {
                        let h1 = Plasma.hash(k * 97 + j, d, dframe), h2 = Plasma.hash(k * 97 + j, d + 5, dframe)
                        let spread = 6 + 20 * energy
                        let x = q.x + CGFloat((h1 - 0.5) * 2 * spread), y = q.y + CGFloat((h2 - 0.5) * 2 * spread)
                        let sz = CGFloat(0.8 + 1.4 * h1 * h2)
                        l.fill(Path(ellipseIn: CGRect(x: x, y: y, width: sz, height: sz)),
                               with: .color(col.opacity(0.1 + 0.45 * a * h2)))
                    }
                }
            }
            // Soft fade at the slice's two side edges
            l.blendMode = .destinationIn
            let e1 = Deck.pt(outer, t - 59), e2 = Deck.pt(outer, t + 59)
            l.fill(slice, with: .linearGradient(Gradient(stops: [
                .init(color: .white.opacity(0), location: 0), .init(color: .white, location: 0.15),
                .init(color: .white, location: 0.85), .init(color: .white.opacity(0), location: 1),
            ]), startPoint: e1, endPoint: e2))
        }
    }

    /// Lightning, from about -12 dBFS on any stage: arcs inside the loop, and from the input ring
    /// bolts that strike outward, past the circle. More, longer and brighter towards 0 dB.
    private func drawLightning(_ ctx: inout GraphicsContext, _ time: Double) {
        let frame = Int(time * 18)
        let inner = Deck.padRadius + 8, outer = Deck.rim - 4
        var bolts: [(path: Path, flare: CGPoint, heat: Double, loop: Int)] = []
        for i in 0..<3 where !isOff(i) {
            var hottest = 0.0
            for (stage, band) in Deck.bands.enumerated() {
                let lv = model.meter(Meter.at(i, stage))
                let db = lv > 0.0001 ? 20 * log10(Double(lv)) : -120
                guard db > -12 else { continue }
                let heat = min(1, (db + 12) / 12)
                hottest = max(hottest, heat)
                for b in 0..<2 where Plasma.hash(frame, stage * 5 + b, i) < 0.12 + 0.55 * heat {
                    let bolt = Plasma.bolt(loop: i, r: (band.r0 + band.r1) / 2, inner: inner, outer: outer,
                                           seed: frame &* 37 &+ stage &* 11 &+ b)
                    bolts.append((bolt.path, bolt.flare, heat, i))
                    if bolts.count > 12 { break }
                }
            }
            // Out past the rim: rarer, only when the loop is properly hot
            if hottest > 0.35 {
                for b in 0..<2 where Plasma.hash(frame, 90 + b, i) < 0.35 * hottest {
                    let bolt = Plasma.outBolt(loop: i, heat: hottest, seed: frame &* 53 &+ i &* 7 &+ b)
                    bolts.append((bolt.path, bolt.flare, hottest, i))
                }
            }
        }
        guard !bolts.isEmpty else { return }
        ctx.drawLayer { gl in
            gl.addFilter(.blur(radius: 6))
            gl.blendMode = .plusLighter
            for b in bolts { gl.stroke(b.path, with: .color(loopColors[b.loop].opacity(0.6 + 0.3 * b.heat)), lineWidth: 8) }
        }
        for b in bolts {
            ctx.stroke(b.path, with: .color(loopColors[b.loop].opacity(0.9)), lineWidth: 2.4)
            ctx.stroke(b.path, with: .color(.white.opacity(0.9)), lineWidth: 0.9)
            let r = 8 + 12 * b.heat
            ctx.fill(Path(ellipseIn: CGRect(x: b.flare.x - r, y: b.flare.y - r, width: 2 * r, height: 2 * r)),
                     with: .radialGradient(Gradient(colors: [.white.opacity(0.8), loopColors[b.loop].opacity(0.35), .clear]),
                                           center: b.flare, startRadius: 0, endRadius: r))
        }
    }

    /// Feedback between loops made visible: when a loop sends into another, strands leave the
    /// sender's inner part (where its signal ends), cross the border and flow into the receiver's rim
    /// (where it enters), shading from one loop's colour to the other's. More send, brighter and more.
    private func drawSendStreams(_ ctx: inout GraphicsContext, time: Double) {
        let inner = Deck.padRadius + 10, outer = Deck.rim - 4
        let ring = Path { p in
            p.addEllipse(in: CGRect(x: Deck.c.x - Deck.rim, y: Deck.c.y - Deck.rim, width: 2 * Deck.rim, height: 2 * Deck.rim))
            p.addEllipse(in: CGRect(x: Deck.c.x - Deck.padRadius - 4, y: Deck.c.y - Deck.padRadius - 4,
                                    width: 2 * (Deck.padRadius + 4), height: 2 * (Deck.padRadius + 4)))
        }
        var streams: [(pts: [CGPoint], alphas: [Double], from: Int, to: Int, g: Double)] = []
        for from in 0..<3 {
            for d in [1, 2] {
                let to = (from + d) % 3
                let amount = Map.fb(model.values[P.fb(from, to)])
                let lvl = model.meter(Meter.at(from, Meter.phase)) * amount
                let g = Deck.glow(lvl)
                guard g > 0.03, !isOff(from) else { continue }
                let delta = d == 1 ? 120.0 : -120.0             // next loop sits at the larger angle
                for k in 0..<2 {
                    let h = (1...6).map { Plasma.hash(from * 3 + to, k, $0) }
                    let lag = 0.45
                    // The head travels from 0 (inside the sender) to 1 + lag; the trail follows it in.
                    let head = (time * (0.07 + 0.05 * h[0] + 0.08 * g) + h[1]).truncatingRemainder(dividingBy: 1) * (1 + lag)
                    var pts: [CGPoint] = [], alphas: [Double] = []
                    let steps = 36
                    for j in 0...steps {
                        let u = Double(j) / Double(steps)
                        let p = head - lag * (1 - u)
                        guard p >= 0 && p <= 1 else { continue }
                        let sm = p * p * (3 - 2 * p)
                        var rho = 0.8 - 0.75 * sm                 // inner part of sender → rim of receiver
                        rho += 0.08 * sin(p * 9 + time * (1 + 2 * g) + 6.28 * h[2])
                        let wob = 10 * sin(p * 7 - time * (0.8 + 1.5 * g) + 6.28 * h[3]) + 8 * (h[4] - 0.5)
                        let ang = Deck.sliceCentre[from] + delta * (0.08 + 0.84 * sm) + wob
                        rho = min(1, max(0, rho))
                        pts.append(Deck.pt(outer - (outer - inner) * CGFloat(rho), ang))
                        alphas.append(pow(sin(.pi * u), 0.8) * pow(sin(.pi * p), 0.5))
                    }
                    if pts.count > 3 { streams.append((pts, alphas, from, to, g)) }
                }
            }
        }
        guard !streams.isEmpty else { return }

        func soft(_ c: inout GraphicsContext, _ st: (pts: [CGPoint], alphas: [Double], from: Int, to: Int, g: Double),
                  _ a: Double, _ width: CGFloat, silver: Bool) {
            let n = st.pts.count - 1
            var j = 0
            while j < n {
                let e = min(n, j + 3)
                var piece = Path()
                piece.addLines(Array(st.pts[j...e]))
                let mid = (j + e) / 2
                let f = Double(mid) / Double(n)
                let col = silver ? (f < 0.5 ? loopSilver[st.from] : loopSilver[st.to])
                                 : (f < 0.5 ? loopColors[st.from] : loopColors[st.to])
                c.stroke(piece, with: .color(col.opacity(a * (0.15 + 0.85 * st.g) * st.alphas[mid])),
                         style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                j = e
            }
        }

        ctx.drawLayer { l in
            l.clip(to: ring, style: FillStyle(eoFill: true))
            l.blendMode = .plusLighter
            if !calm {
                l.drawLayer { h in
                    h.addFilter(.blur(radius: 14))
                    h.blendMode = .plusLighter
                    for st in streams { soft(&h, st, 0.3, 20 + 20 * CGFloat(st.g), silver: false) }
                }
            }
            l.drawLayer { h in
                h.addFilter(.blur(radius: 5))
                h.blendMode = .plusLighter
                for st in streams { soft(&h, st, 0.35, 6 + 6 * CGFloat(st.g), silver: false) }
            }
            l.drawLayer { h in
                h.addFilter(.blur(radius: 1.5))
                h.blendMode = .plusLighter
                for st in streams { soft(&h, st, 0.3, 1.2 + 1.0 * CGFloat(st.g), silver: true) }
            }
        }
    }

    private var puckPoint: CGPoint {
        var x = 2 * CGFloat(model.values[P.padX]) - 1, y = 2 * CGFloat(model.values[P.padY]) - 1
        let len = sqrt(x * x + y * y)
        if len > 1 { x /= len; y /= len }
        let reach = Deck.padRadius - 18
        return CGPoint(x: Deck.c.x + x * reach, y: Deck.c.y + y * reach)
    }

    // MARK: Labels

    private var labels: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Strip.all) { s in
                CurvedLabel(text: s.label, r: s.r, mid: s.mid, size: 13,
                            color: .white.opacity(0.9 * opacity(for: s)))
            }
            ForEach(0..<3, id: \.self) { i in
                Text(loopNames[i])
                    .font(.system(size: 14, weight: .heavy, design: .monospaced))
                    .foregroundStyle(loopColors[i].opacity(mixOpacity(i)))
                    .position(Deck.pt(28, Deck.sliceCentre[i]))
            }
            if let note = effectNote {
                ForEach(0..<3, id: \.self) { i in
                    CurvedLabel(text: note.replacingOccurrences(of: "%L", with: loopNames[i]),
                                r: (Deck.fxR0 + Deck.fxR1) / 2, mid: Deck.sliceCentre[i], size: 11,
                                color: .white.opacity(0.7))
                }
            }
        }
        .frame(width: Deck.size.width, height: Deck.size.height)
        .shadow(color: .black, radius: 1.5)
        .shadow(color: .black.opacity(0.8), radius: 4)
        .allowsHitTesting(false)
    }

    // MARK: Chips, switches and footswitches (drawing only; the touch surface handles taps)

    private func spotVisuals(_ spots: [Hotspot]) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(spots) { spot in
                spotView(spot)
            }
        }
        .frame(width: Deck.size.width, height: Deck.size.height)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func spotView(_ spot: Hotspot) -> some View {
        let held = isHeld(.spot(spot.kind))
        switch spot.kind {
        case .chip(let i, let id):
            let fx = (i < effects.count ? effects[i] : []).first(where: { $0.id == id })
            let name = fit(fx?.name ?? "", in: spot.arcLength - 12, size: 12)
            let off = fx?.bypassed ?? false
            ZStack(alignment: .topLeading) {
                spot.shape.fill(loopColors[i].opacity(held ? 0.55 : (off ? 0.08 : 0.3)))
                spot.shape.stroke(loopColors[i].opacity(off ? 0.3 : 0.9), lineWidth: 1.5)
                CurvedLabel(text: name, r: spot.rMid, mid: spot.mid, size: 12,
                            color: .white.opacity(off ? 0.45 : 1), weight: .semibold, monospaced: false)
            }
        case .add(let i):
            ZStack(alignment: .topLeading) {
                spot.shape.fill(loopColors[i].opacity(held ? 0.35 : 0.04))
                spot.shape.stroke(loopColors[i], style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                Text("+")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(loopColors[i])
                    .position(Deck.pt(spot.rMid, spot.mid))
            }
        case .slope(let i):
            let on = model.values[P.loop(i, P.slope)] > 0.5
            toggleVisual(spot, text: on ? "12dB" : "6dB", on: on, loop: i, held: held)
        case .invert(let i):
            let on = model.values[P.loop(i, P.invert)] > 0.5
            toggleVisual(spot, text: "INV", on: on, loop: i, held: held)
        case .foot(let i):
            let on = !isOff(i)
            ZStack(alignment: .topLeading) {
                spot.shape.fill(on ? loopColors[i].opacity(held ? 1 : 0.85) : Color.white.opacity(held ? 0.16 : 0.07))
                spot.shape.stroke(loopColors[i].opacity(on ? 0 : 0.7), lineWidth: 1.5)
                CurvedLabel(text: "LOOP \(loopNames[i])", r: spot.rMid, mid: spot.mid, size: 13,
                            color: on ? .black : loopColors[i], weight: .heavy)
            }
        case .mode(let i):
            let mom = model.momentary[i]
            ZStack(alignment: .topLeading) {
                spot.shape.fill(Color.white.opacity(mom ? 0.28 : 0.07))
                CurvedLabel(text: mom ? "MOM" : "LAT", r: spot.rMid, mid: spot.mid, size: 10,
                            color: .white.opacity(0.85))
            }
        }
    }

    private func toggleVisual(_ spot: Hotspot, text: String, on: Bool, loop i: Int, held: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            spot.shape.fill(on ? loopColors[i].opacity(0.85) : Color.white.opacity(held ? 0.16 : 0.06))
            spot.shape.stroke(loopColors[i].opacity(0.8), lineWidth: 1.25)
            CurvedLabel(text: text, r: spot.rMid, mid: spot.mid, size: 11, color: on ? .black : .white)
        }
    }

    /// Shortens a name so it fits along an arc.
    private func fit(_ name: String, in length: CGFloat, size: CGFloat) -> String {
        let maxChars = max(2, Int(length / (size * 0.6)))
        return name.count > maxChars ? String(name.prefix(maxChars - 1)) + "…" : name
    }
}

// MARK: - Pieces

/// Text that follows a ring, flipped on the lower half so it always reads left to right.
struct CurvedLabel: View {
    let text: String
    let r: CGFloat
    let mid: Double
    let size: CGFloat
    let color: Color
    var weight: Font.Weight = .bold
    var monospaced = true

    var body: some View {
        let chars = Array(text)
        let lower = Deck.isLower(mid)
        let step = Double(size * (monospaced ? 0.66 : 0.6) / r) * 180 / .pi
        let dir: Double = lower ? -1 : 1
        let start = mid - dir * step * Double(chars.count - 1) / 2
        ZStack(alignment: .topLeading) {
            ForEach(Array(chars.enumerated()), id: \.offset) { k, ch in
                let a = start + dir * step * Double(k)
                Text(String(ch))
                    .font(.system(size: size, weight: weight, design: monospaced ? .monospaced : .default))
                    .foregroundStyle(color)
                    .fixedSize()
                    .rotationEffect(.degrees(a + (lower ? -90 : 90)))
                    .position(Deck.pt(r, a))
            }
        }
        .frame(width: Deck.size.width, height: Deck.size.height)
        .allowsHitTesting(false)
    }
}

/// Scales the deck to fill whatever space it gets.
struct DeckFit<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width / Deck.size.width, geo.size.height / Deck.size.height)
            content()
                .frame(width: Deck.size.width, height: Deck.size.height)
                .scaleEffect(s)
                .frame(width: Deck.size.width * s, height: Deck.size.height * s)
                .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

// MARK: - Corner panels (outside the circle)

/// How much to shrink the corner panels so they never reach the circle.
/// The circle fills the shorter side; a panel of `panel` size in a corner must stay outside it.
enum CornerFit {
    static func scale(screen: CGSize, panel: CGSize = CGSize(width: 254, height: 196)) -> CGFloat {
        let r = min(screen.width, screen.height) / 2 * (Deck.footOuter + 6) / (Deck.size.width / 2)
        var s: CGFloat = 1
        while s > 0.5 {
            let dx = screen.width / 2 - panel.width * s
            let dy = screen.height / 2 - panel.height * s
            if dx * dx + dy * dy >= r * r { break }
            s -= 0.05
        }
        return s
    }
}

/// Bottom-left corner: DRY, WET, MASTER and the output level.
struct DeckOutputPanel<M: KleinControlling>: View {
    @ObservedObject var model: M

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("OUTPUT").font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(.secondary)
                Spacer()
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                    let lvl = model.meter(Meter.output)
                    Capsule()
                        .fill(Deck.hot(lvl) ? Color.kbHot : loopColors[0])
                        .frame(width: max(4, 60 * CGFloat(Deck.glow(lvl))), height: 6)
                        .frame(width: 60, alignment: .leading)
                }
            }
            HStrip(label: "DRY", value: model.values[P.dry], text: KnobFormat.gain.text(model.values[P.dry])) { model.set(P.dry, $0) }
            HStrip(label: "WET", value: model.values[P.wet], text: KnobFormat.gain.text(model.values[P.wet])) { model.set(P.wet, $0) }
            HStrip(label: "MASTER", value: model.values[P.master], text: KnobFormat.gain.text(model.values[P.master])) { model.set(P.master, $0) }
        }
        .padding(12)
        .frame(width: 230)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.kbPanel.opacity(0.9)))
    }
}

/// Bottom-right corner: TRAILS, PING, PANIC, SAFE.
struct DeckGlobalPanel<M: KleinControlling>: View {
    @ObservedObject var model: M

    private var trails: Int { Int(model.values[P.trails].rounded()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TRAILS").font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { m in
                    pill(["NONE", "SENDS", "ALL"][m], on: trails == m, tint: .white) { model.set(P.trails, Float(m)) }
                }
            }
            HStack(spacing: 6) {
                pill("PING", on: false, tint: .white) { model.ping() }
                pill("PANIC", on: false, tint: .red) { model.panic() }
                pill("SAFE", on: model.values[P.safety] > 0.5, tint: .green) { model.toggleValue(P.safety) }
            }
        }
        .padding(12)
        .frame(width: 230, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.kbPanel.opacity(0.9)))
    }

    /// Reacts the instant a finger lands, and several can be pressed at once.
    private func pill(_ text: String, on: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .bold, design: .monospaced))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(Capsule().fill(on ? tint.opacity(0.85) : Color.white.opacity(0.07)))
            .overlay(Capsule().stroke(tint.opacity(0.6), lineWidth: 1))
            .foregroundStyle(on ? Color.black : tint)
            .overlay(MultiTouchSurface(began: { _, _, _ in action() }, moved: { _, _, _ in }, ended: { _, _, _, _ in }))
    }
}

/// A straight touch strip for the corner panels (multitouch, reacts on touch-down).
struct HStrip: View {
    let label: String
    let value: Float
    let text: String
    let onChange: (Float) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .frame(width: 54, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12))
                    Capsule().fill(Color.white.opacity(0.75))
                        .frame(width: max(16, g.size.width * CGFloat(value)))
                }
                .overlay(MultiTouchSurface(
                    began: { _, q, size in onChange(Float(min(1, max(0, q.x / max(1, size.width))))) },
                    moved: { _, q, size in onChange(Float(min(1, max(0, q.x / max(1, size.width))))) },
                    ended: { _, _, _, _ in }))
            }
            .frame(height: 30)
            Text(text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 62, alignment: .trailing)
        }
    }
}

/// The value you're touching, shown beside the circle.
struct DeckReadout: View {
    let text: String?

    var body: some View {
        Text(text ?? " ")
            .font(.system(size: 17, weight: .semibold, design: .monospaced))
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(width: 230, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(text == nil ? 0 : 0.6)))
            .foregroundStyle(.white)
    }
}


/// Shapes for the plasma texture, in deck coordinates.
enum Plasma {
    /// A free-floating strand: the recent trail of a point that wanders through the slice on its own
    /// slow, looping path (no fixed ends). Louder loops make the trail longer and more restless.
    static func strand(loop i: Int, k: Int, inner: CGFloat, outer: CGFloat, energy: Double, time: Double) -> [CGPoint] {
        let c = Deck.sliceCentre[i]
        let h = (1...8).map { hash(i, k, $0) }
        let rate = 0.09 + 0.07 * h[0]
        let trail = (2.5 + 4.5 * energy) * (0.7 + 0.6 * h[1])   // seconds of path behind the head
        let wob = 0.04 + 0.1 * energy
        let steps = 42
        var pts: [CGPoint] = []
        for j in 0...steps {
            let u = Double(j) / Double(steps)
            let tau = (time - trail * (1 - u)) * rate * 6.28
            // Where along the signal path (0 rim … 1 centre) and how far sideways (-1 … 1)
            var rho = 0.5 + 0.42 * (0.6 * sin(tau * (1 + h[2]) + 6.28 * h[3]) + 0.4 * sin(tau * (2.3 + h[4]) + 6.28 * h[5]))
            var side = 0.85 * (0.6 * sin(tau * (0.8 + h[6]) + 6.28 * h[7]) + 0.4 * sin(tau * (1.9 + h[3]) + 6.28 * h[1]))
            // Restless ripple running along the trail
            rho += wob * sin(u * 14 - time * (1.5 + 3 * energy) + 6.28 * h[4])
            side += wob * 1.2 * cos(u * 11 - time * (1.2 + 2.5 * energy) + 6.28 * h[6])
            rho = min(1, max(0, rho)); side = min(1, max(-1, side))
            let r = outer - (outer - inner) * CGFloat(rho)
            pts.append(Deck.pt(r, c + 56 * side))
        }
        return pts
    }

    /// A bolt from the loop's rim striking outward, past the circle into the dark.
    static func outBolt(loop i: Int, heat: Double, seed: Int) -> (path: Path, flare: CGPoint) {
        let c = Deck.sliceCentre[i]
        let a0 = c - 50 + 100 * hash(seed, 1, i)
        let start = Deck.pt(Deck.rim - 10, a0)
        let reach = (90 + 170 * heat) * (0.6 + 0.4 * hash(seed, 2, i))
        let ang = (a0 + (hash(seed, 3, i) - 0.5) * 60) * .pi / 180
        let end = CGPoint(x: start.x + CGFloat(cos(ang) * reach), y: start.y + CGFloat(sin(ang) * reach))
        let dx = end.x - start.x, dy = end.y - start.y
        let len = max(1, sqrt(dx * dx + dy * dy))
        let nx = -dy / len, ny = dx / len
        var pts: [CGPoint] = [start]
        var flare = start
        let kinks = 6
        for j in 1...kinks {
            let u = CGFloat(j) / CGFloat(kinks)
            let side = j == kinks ? CGFloat(hash(seed, 20, i) - 0.5) * 20 : CGFloat(hash(seed, 10 + j, i) - 0.5) * 40
            let target = CGPoint(x: start.x + dx * u + nx * side, y: start.y + dy * u + ny * side)
            let prev = pts[pts.count - 1]
            for m in 1...3 {
                let v = CGFloat(m) / 3
                let jit = m == 3 ? 0 : CGFloat(hash(seed, 40 + j * 4 + m, i) - 0.5) * 6
                pts.append(CGPoint(x: prev.x + (target.x - prev.x) * v + nx * jit,
                                   y: prev.y + (target.y - prev.y) * v + ny * jit))
            }
            if j == 1 { flare = target }
        }
        var path = Path()
        path.addLines(pts)
        return (path, flare)
    }

    /// A crisp zigzag of electricity: a few long strokes with sharp kinks, mostly heading inward,
    /// plus fine jitter. Returns the path and the brightest kink for a flare.
    static func bolt(loop i: Int, r: CGFloat, inner: CGFloat, outer: CGFloat, seed: Int) -> (path: Path, flare: CGPoint) {
        let c = Deck.sliceCentre[i]
        let a0 = c - 45 + 90 * hash(seed, 1, i)
        let start = Deck.pt(min(outer, r + 30), a0)
        let reach = 70 + 90 * hash(seed, 2, i)
        let ang = (a0 + 180 + (hash(seed, 3, i) - 0.5) * 70) * .pi / 180   // roughly toward the centre
        let end = CGPoint(x: start.x + CGFloat(cos(ang) * reach), y: start.y + CGFloat(sin(ang) * reach))
        let dx = end.x - start.x, dy = end.y - start.y
        let len = max(1, sqrt(dx * dx + dy * dy))
        let nx = -dy / len, ny = dx / len
        let kinks = 5
        var pts: [CGPoint] = [start]
        var flare = start
        for j in 1...kinks {
            let u = CGFloat(j) / CGFloat(kinks)
            let side = j == kinks ? 0 : CGFloat(hash(seed, 10 + j, i) - 0.5) * 34
            let target = CGPoint(x: start.x + dx * u + nx * side, y: start.y + dy * u + ny * side)
            // fine jitter between kinks
            let prev = pts[pts.count - 1]
            for m in 1...3 {
                let v = CGFloat(m) / 3
                let jit = m == 3 ? 0 : CGFloat(hash(seed, 40 + j * 4 + m, i) - 0.5) * 5
                pts.append(CGPoint(x: prev.x + (target.x - prev.x) * v + nx * jit,
                                   y: prev.y + (target.y - prev.y) * v + ny * jit))
            }
            if j == 2 { flare = target }
        }
        var path = Path()
        path.addLines(pts.map { p in
            let pp = Deck.polar(p)
            return Deck.pt(min(outer, max(inner, pp.r)), pp.deg)
        })
        return (path, flare)
    }

    /// Cheap repeatable pseudo-random number in 0..<1.
    static func hash(_ a: Int, _ b: Int, _ c: Int) -> Double {
        var h = UInt64(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663 ^ c &* 83492791)
        h ^= h >> 33; h = h &* 0xff51afd7ed558ccd
        h ^= h >> 33; h = h &* 0xc4ceb9fe1a85ec53
        h ^= h >> 33
        return Double(h % 10000) / 10000
    }
}

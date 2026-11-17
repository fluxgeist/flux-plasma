import SwiftUI
import UIKit
import Foundation
import Combine

// The LED controller simulation: the future 3D-printed Flux Plasma object, 19 cm across,
// shown at true size. Same parameters in the same places as the touch deck, but only LEDs show
// them, and only contact points and the outer touch ring take your fingers.
// See the design doc "Flux Plasma: physical controller design".

// MARK: - Physical model

enum LEDSim {
    /// The 800-unit deck is the 190 mm active area (LEDs and touch ring).
    static let activeMM: CGFloat = 190
    static let unitsPerMM: CGFloat = Deck.size.width / activeMM      // about 4.2 units per mm

    static let outerR: CGFloat = 379            // LEDs of the outer touch ring (about 90 mm)
    static let touchR0: CGFloat = 358, touchR1: CGFloat = 400
    static let onR: CGFloat = 336               // loop on/off LED, in the send ring's middle gap
    static let slopeR: CGFloat = 255
    static let invR: CGFloat = 120
    static let fxR: CGFloat = (Deck.fxR0 + Deck.fxR1) / 2
    static let padLEDR: CGFloat = 66
    /// How far around the object the table glow is drawn.
    static let tableMargin: CGFloat = 200
    /// Each loop's outer arc spans its slice centre ± this many degrees.
    static let arcHalf: Double = 54
    /// Degrees of sliding for the full range of a parameter (about one arc).
    static let sweep: Double = 108

    enum Density: Int, CaseIterable {
        /// 144 LEDs per metre facing up; a COB strip at 180; or 144 per metre turned sideways
        /// inside a groove, so you only see their light on the groove's far wall (indirect).
        case dots144 = 144, cob180 = 180, indirect = 1
        /// Kintsugi: every level of the signal path is one continuous jagged crack around the
        /// circle, with light (144 LEDs per metre) underneath, filling along the crack.
        case crack = 2
    }

    /// Distance between LED centres, in deck units.
    static func pitch(_ d: Density) -> CGFloat {
        let perMetre = d.rawValue < 100 ? 144 : d.rawValue
        return 1000 / CGFloat(perMetre) * unitsPerMM
    }

    /// The levels of the signal path, outside in: touch ring, sends, PRE/SELF, filters, makeup,
    /// effects, phase, mix. In Crack mode each one is a single fracture around the whole circle.
    static let crackRings: [CGFloat] = [379, 336, 297, 255, 211, 166, 120, 66]

    /// A point on the crack of the level at radius R, and how wide the crack is there. Straight
    /// pieces about 3 mm long with kinks between them, a slow wander, and a width that varies
    /// like a real fracture (about 0.5 to 1.6 mm). Always the same shape for the same ring.
    static func crack(_ R: CGFloat, _ deg: Double) -> (p: CGPoint, w: CGFloat) {
        let n = max(12, Int((2 * .pi * R / 13).rounded()))
        let step = 360.0 / Double(n)
        var a = deg.truncatingRemainder(dividingBy: 360)
        if a < 0 { a += 360 }
        let x = a / step
        let k = Int(x) % n, k2 = (k + 1) % n
        let f = x - floor(x)
        let seed = Int(R)
        let j1 = Plasma.hash(k, seed, 7) - 0.5, j2 = Plasma.hash(k2, seed, 7) - 0.5
        let wander = 2.5 * sin(a * .pi / 180 * 3 + Double(seed))
        let r = R + CGFloat((j1 + (j2 - j1) * f) * 9 + wander)
        let w1 = Plasma.hash(k, seed, 13), w2 = Plasma.hash(k2, seed, 13)
        let w = CGFloat(2.2 + 4.5 * (w1 + (w2 - w1) * f))
        return (Deck.pt(r, deg), w)
    }

    /// The stretch of a crack between two angles, following its kinks.
    static func crackPath(_ R: CGFloat, from a1: Double, to a2: Double) -> Path {
        let n = max(2, Int(abs(a2 - a1) / 0.6))
        var p = Path()
        for k in 0...n {
            let q = crack(R, a1 + (a2 - a1) * Double(k) / Double(n)).p
            if k == 0 { p.move(to: q) } else { p.addLine(to: q) }
        }
        return p
    }

    /// Label height: printable with a 0.4 mm nozzle (5 mm capitals, strokes over 0.8 mm).
    static let labelCapMM: CGFloat = 5
    static var labelFontSize: CGFloat { labelCapMM * unitsPerMM / 0.7 }

    /// Labels sit in the dark gap just inside their row of LEDs.
    static func labelRadius(forRow r: CGFloat) -> CGFloat {
        switch r {
        case 336: return 316
        case 297: return 276
        case 255: return 233
        case 211: return 188
        default: return 97
        }
    }

    /// Short names for printing.
    static func shortName(_ s: Strip) -> String {
        switch s.label {
        case "HPF": return "HP"
        case "LPF": return "LP"
        case "MAKEUP": return "MAKE"
        case "PHASE": return "PH"
        default: return s.label
        }
    }

    /// Angles (degrees) of every LED on a full ring of radius r: the strip runs all the way round.
    static func ringAngles(_ r: CGFloat, _ d: Density) -> [Double] {
        let n = max(6, Int((2 * .pi * r / pitch(d)).rounded()))
        return (0..<n).map { (Double($0) + 0.5) * 360 / Double(n) - 180 }
    }

    /// The LEDs of a ring inside an arc, ordered from `from` toward `to`.
    static func arcLEDs(r: CGFloat, from: Double, to: Double, _ d: Density) -> [Double] {
        let mid = (from + to) / 2, lo = min(from, to), hi = max(from, to)
        let inside = ringAngles(r, d).map { mid + Deck.wrap($0 - mid) }.filter { $0 >= lo && $0 <= hi }
        return inside.sorted { abs($0 - from) < abs($1 - from) }
    }

    /// Brightness of each LED of a bar showing `fill` (0...1): fully lit LEDs, then one partly lit
    /// edge LED, so behind a diffuser the end of the bar seems to glide instead of jump.
    static func bar(count n: Int, fill f: Double) -> [Double] {
        let x = max(0, min(1, f)) * Double(n)
        return (0..<n).map { k in max(0, min(1, x - Double(k))) }
    }

    /// Points per millimetre on this screen (13-inch iPad Pro: 264 pixels per inch).
    @MainActor static func pointsPerMM() -> CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let native = scene?.screen.nativeScale ?? 2
        return 264 / 25.4 / native
    }

    /// Points the 190 mm object takes at true size.
    @MainActor static var trueSidePoints: CGFloat { activeMM * pointsPerMM() }
}

/// Shows its 800 × 800 content at true physical size, or as large as fits if the screen is smaller.
struct TrueSizeFit<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geo in
            let side = min(LEDSim.trueSidePoints, min(geo.size.width, geo.size.height))
            content()
                .frame(width: Deck.size.width, height: Deck.size.height)
                .scaleEffect(side / Deck.size.width)
                .frame(width: side, height: side)
                .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

/// One LED: where it sits, its colour and how bright it is (0 = off).
struct LEDDot {
    let r: CGFloat
    let deg: Double
    let color: Color
    let b: Double
}

// MARK: - Touch state

@MainActor
final class LEDTouches: ObservableObject {
    enum Target: Equatable {
        case arc(Int), contact(Int), on(Int), slope(Int), invert(Int), chip(Int, UUID), add(Int), pad
    }
    struct Finger {
        var target: Target
        var start: CGPoint
        var lastDeg: Double
        var moved = false
        var wasOn = false
        var longPressed = false
        /// On the outer arc: the parameter this finger is playing.
        var param: Int?
    }

    var fingers: [ObjectIdentifier: Finger] = [:]
    var timers: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// The parameter each outer arc holds (empty or one). Arc i sits outside loop i, but may be
    /// borrowed by a parameter of another loop.
    @Published var assigned: [[Int]] = [[], [], []]
    /// When each arc was last used (given a parameter, or played): the least recently used one
    /// gives way when all three are taken.
    var lastUsed: [Date] = [.distantPast, .distantPast, .distantPast]
    /// Arcs with a finger on them right now.
    @Published var touchingArc: Set<Int> = []
    @Published var menu: DeckTouches.Menu?
}

// MARK: - The LED controller

struct LEDDeck<M: KleinControlling>: View {
    @ObservedObject var model: M
    let effects: [[EffectChip]]
    let onOpenEffect: (Int, UUID) -> Void
    let onAddEffect: (Int) -> Void
    var actions = EffectActions()
    var readout: Binding<String?> = .constant(nil)
    var density: LEDSim.Density = .dots144
    /// 0 = bare LEDs, 1 = thick diffuser.
    var diffuser: Double = 0.5
    @StateObject private var touches = LEDTouches()

    private var hasActions: Bool { actions.bypass != nil || actions.move != nil || actions.remove != nil }

    var body: some View {
        let spots = fxSpots()
        ZStack(alignment: .topLeading) {
            TimelineView(.animation(minimumInterval: 1.0 / 24)) { tl in
                let time = tl.date.timeIntervalSinceReferenceDate
                Canvas { ctx, _ in draw(&ctx, time, spots) }
                    .drawingGroup()
                    .background {
                        // The table around the object, lit by the outward-facing ring
                        Canvas { ctx, _ in
                            ctx.translateBy(x: LEDSim.tableMargin, y: LEDSim.tableMargin)
                            drawTableGlow(&ctx, time)
                        }
                        .frame(width: Deck.size.width + 2 * LEDSim.tableMargin,
                               height: Deck.size.height + 2 * LEDSim.tableMargin)
                        .drawingGroup()
                        .allowsHitTesting(false)
                    }
            }
            .frame(width: Deck.size.width, height: Deck.size.height)
            labels(spots)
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

    // MARK: Helpers

    private func isOff(_ i: Int) -> Bool { model.values[P.loop(i, P.on)] < 0.5 }
    private func dim(_ i: Int) -> Double { isOff(i) ? 0.3 : 1 }

    private func loopsOf(send id: Int) -> (Int, Int) {
        for from in 0..<3 { for to in 0..<3 where P.fb(from, to) == id { return (from, to) } }
        return (0, 0)
    }

    private func strip(_ id: Int?) -> Strip? {
        guard let id else { return nil }
        return Strip.all.first(where: { $0.id == id })
    }

    /// What's on arc i: one parameter at most, filling the whole arc.
    private func arcParts(_ i: Int) -> [(strip: Strip, lo: Double, hi: Double)] {
        let t = Deck.sliceCentre[i]
        guard let s = strip(touches.assigned[i].first) else { return [] }
        return [(s, t - LEDSim.arcHalf, t + LEDSim.arcHalf)]
    }

    private func isOnArc(_ s: Strip) -> Bool { touches.assigned.contains { $0.contains(s.id) } }

    /// Whether a parameter fills its arc counter-clockwise. Everything grows clockwise, except
    /// sends, which grow toward their target loop as seen from the arc they're on.
    private func fillsBackward(_ s: Strip, onArc j: Int) -> Bool {
        guard s.isSend else { return false }
        let d = Deck.wrap(Deck.sliceCentre[loopsOf(send: s.id).1] - Deck.sliceCentre[j])
        if abs(d) < 1 { return towardPrevious(s) }
        return d < 0
    }

    /// Where a tapped parameter goes: one parameter per arc, three at most. It takes the closest
    /// free arc (its own loop's, else the nearest neighbouring slice's). When all three are taken,
    /// it replaces the one touched least recently. Tapping a parameter that's on an arc takes it off.
    private func toggleOnArc(_ s: Strip) {
        if let j = touches.assigned.firstIndex(where: { $0.contains(s.id) }) {
            touches.assigned[j] = []
            readout.wrappedValue = "\(loopNames[s.loop]) \(LEDSim.shortName(s)) off the arc"
            return
        }
        let byDistance = (0..<3).sorted {
            abs(Deck.wrap(Deck.sliceCentre[$0] - s.mid)) < abs(Deck.wrap(Deck.sliceCentre[$1] - s.mid))
        }
        let leastRecent = (0..<3).min { touches.lastUsed[$0] < touches.lastUsed[$1] } ?? byDistance[0]
        let target = byDistance.first(where: { touches.assigned[$0].isEmpty }) ?? leastRecent
        touches.assigned[target] = [s.id]
        touches.lastUsed[target] = Date()
        showReadout(s, model.values[s.id])
        if target != s.loop { readout.wrappedValue = (readout.wrappedValue ?? "") + "  · on loop \(loopNames[target])'s arc" }
    }

    /// Sends grow toward their target loop; everything else grows clockwise.
    private func towardPrevious(_ s: Strip) -> Bool {
        s.isSend && loopsOf(send: s.id).1 != (s.loop + 1) % 3
    }

    /// Effect chips on the EFFECTS ring (same places as on the touch deck; adding effects
    /// stays in the touch deck).
    private func fxSpots() -> [Hotspot] {
        var list: [Hotspot] = []
        for i in 0..<3 {
            let t = Deck.sliceCentre[i]
            let fx = i < effects.count ? effects[i] : []
            let addDeg = 16.0, gap = 2.5, span = 108.0
            let each = fx.isEmpty ? 0 : min(40, (span - addDeg - gap * Double(fx.count)) / Double(fx.count))
            let ends = Deck.reading(t - span / 2, t + span / 2)
            let dir: Double = ends.1 > ends.0 ? 1 : -1
            for (k, e) in fx.enumerated() {
                let a1 = ends.0 + dir * Double(k) * (each + gap)
                list.append(Hotspot(kind: .chip(i, e.id), r0: Deck.fxR0, r1: Deck.fxR1, a1: a1, a2: a1 + dir * each))
            }
        }
        return list
    }

    private func showReadout(_ s: Strip, _ v: Float) {
        let name = s.isSend ? "\(loopNames[s.loop])\(s.label)" : "\(loopNames[s.loop]) \(s.label)"
        readout.wrappedValue = "\(name)  \(s.format.text(v))"
    }

    // MARK: Touch (only contact points, switches, effects, the pad and the outer ring)

    private func hit(_ q: CGPoint, _ spots: [Hotspot]) -> LEDTouches.Target? {
        let (r, deg) = Deck.polar(q)
        if r >= LEDSim.touchR0 && r <= LEDSim.touchR1 {
            for i in 0..<3 where abs(Deck.wrap(deg - Deck.sliceCentre[i])) <= LEDSim.arcHalf + 3 {
                return .arc(i)
            }
            return nil
        }
        if r <= Deck.padRadius + 4 { return .pad }
        for i in 0..<3 {
            let off = Deck.wrap(deg - Deck.sliceCentre[i])
            if abs(r - LEDSim.onR) <= 18 && abs(off) <= 7 { return .on(i) }
            if r >= 238 && r <= 272 && abs(off) <= 10 { return .slope(i) }
            if r >= 104 && r <= 136 && off >= 18 && off <= 55 { return .invert(i) }
        }
        if let s = spots.first(where: { $0.contains(q) }) {
            switch s.kind {
            case .chip(let i, let id): return .chip(i, id)
            case .add(let i): return .add(i)
            default: break
            }
        }
        var best: (id: Int, d: CGFloat)?
        for s in Strip.all {
            guard let d = s.distance(to: q), d <= s.width / 2 + 8 else { continue }
            if best == nil || d < best!.d { best = (s.id, d) }
        }
        return best.map { .contact($0.id) }
    }

    private func began(_ f: ObjectIdentifier, _ q: CGPoint, _ spots: [Hotspot]) {
        guard let target = hit(q, spots) else { return }
        var finger = LEDTouches.Finger(target: target, start: q, lastDeg: Deck.polar(q).deg)
        switch target {
        case .arc(let i):
            touches.touchingArc.insert(i)
            touches.lastUsed[i] = Date()
            if let part = arcParts(i).first {
                finger.param = part.strip.id
                showReadout(part.strip, model.values[part.strip.id])
            } else {
                readout.wrappedValue = "Loop \(loopNames[i]): tap a control to put it on this arc"
            }
        case .contact(let id):
            if let s = strip(id) { toggleOnArc(s) }
        case .on(let i):
            // Tap: on/off. Hold: momentary, it flips back when you let go.
            finger.wasOn = !isOff(i)
            model.set(P.loop(i, P.on), isOff(i) ? 1 : 0)
            startHold(f, menu: nil)
        case .slope(let i):
            model.toggleValue(P.loop(i, P.slope))
        case .invert(let i):
            model.toggleValue(P.loop(i, P.invert))
        case .chip(let i, let id):
            if hasActions {
                let fx = (i < effects.count ? effects[i] : []).first(where: { $0.id == id })
                startHold(f, menu: DeckTouches.Menu(loop: i, effect: id, name: fx?.name ?? "Effect",
                                                    bypassed: fx?.bypassed ?? false))
            }
        case .add:
            break
        case .pad:
            setPad(q)
        }
        touches.fingers[f] = finger
    }

    private func moved(_ f: ObjectIdentifier, _ q: CGPoint) {
        guard var finger = touches.fingers[f] else { return }
        if !finger.moved, hypot(q.x - finger.start.x, q.y - finger.start.y) > 14 {
            finger.moved = true
            touches.timers[f]?.cancel()
        }
        let deg = Deck.polar(q).deg
        switch finger.target {
        case .arc(let i):
            let d = Deck.wrap(deg - finger.lastDeg)
            finger.lastDeg = deg
            if let id = finger.param {
                slide(id, onArc: i, by: d)
                touches.lastUsed[i] = Date()
            }
        case .pad:
            setPad(q)
        default:
            break
        }
        touches.fingers[f] = finger
    }

    private func ended(_ f: ObjectIdentifier, _ q: CGPoint, _ cancelled: Bool, _ spots: [Hotspot]) {
        touches.timers[f]?.cancel()
        touches.timers[f] = nil
        guard let finger = touches.fingers.removeValue(forKey: f) else { return }
        switch finger.target {
        case .arc(let i):
            let still = touches.fingers.values.contains { $0.target == .arc(i) }
            if !still { touches.touchingArc.remove(i) }
        case .on(let i):
            if finger.longPressed { model.set(P.loop(i, P.on), finger.wasOn ? 1 : 0) }
        case .chip(let i, let id):
            if !cancelled, !finger.longPressed, !finger.moved { onOpenEffect(i, id) }
        case .add(let i):
            if !cancelled, spots.first(where: { $0.kind == .add(i) })?.contains(q) == true { onAddEffect(i) }
        default:
            break
        }
        if touches.fingers.isEmpty { readout.wrappedValue = nil }
    }

    private func startHold(_ f: ObjectIdentifier, menu: DeckTouches.Menu?) {
        let touches = self.touches
        touches.timers[f] = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, var finger = touches.fingers[f], !finger.moved else { return }
            finger.longPressed = true
            touches.fingers[f] = finger
            if let menu { touches.menu = menu }
        }
    }

    /// Relative: the value moves from where it is by how far the finger travels along the arc.
    /// Clockwise = more (more light on the bar); sends grow toward their target loop.
    private func slide(_ id: Int, onArc j: Int, by d: Double) {
        guard let s = strip(id) else { return }
        var sign = fillsBackward(s, onArc: j) ? -1.0 : 1.0
        if s.inverted { sign = -sign }
        let v = max(0, min(1, model.values[s.id] + Float(d / LEDSim.sweep * sign)))
        if v != model.values[s.id] { model.set(s.id, v) }
        showReadout(s, v)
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

    private var puckPoint: CGPoint {
        var x = 2 * CGFloat(model.values[P.padX]) - 1, y = 2 * CGFloat(model.values[P.padY]) - 1
        let len = sqrt(x * x + y * y)
        if len > 1 { x /= len; y /= len }
        let reach = Deck.padRadius - 18
        return CGPoint(x: Deck.c.x + x * reach, y: Deck.c.y + y * reach)
    }

    // MARK: Drawing

    private func draw(_ ctx: inout GraphicsContext, _ time: Double, _ spots: [Hotspot]) {
        var dots: [LEDDot] = []
        let pulse = 0.82 + 0.18 * sin(time * 4)

        // Parameter bars: lit LEDs show the value; the one on the arc is bright and breathes
        for s in Strip.all {
            let angles = LEDSim.arcLEDs(r: s.r, from: s.start, to: s.end, density)
            let sel = isOnArc(s)
            let base = (sel ? pulse : 0.45) * dim(s.loop)
            let v = Double(model.values[s.id])
            let lv = LEDSim.bar(count: angles.count, fill: s.inverted ? 1 - v : v)
            for (k, a) in angles.enumerated() {
                // On an arc: never fully dark, so you can find it even at zero
                let b = sel ? max(0.12 * dim(s.loop), lv[k] * base) : lv[k] * base
                dots.append(LEDDot(r: s.r, deg: a, color: loopColors[s.loop], b: b))
            }
        }

        for i in 0..<3 {
            let t = Deck.sliceCentre[i]
            let col = loopColors[i]

            dots += outerArc(i, time)

            // Loop on/off, 6/12 dB, INV
            dots.append(LEDDot(r: LEDSim.onR, deg: t, color: col, b: isOff(i) ? 0 : 1))
            dots.append(LEDDot(r: LEDSim.slopeR, deg: t, color: col,
                               b: model.values[P.loop(i, P.slope)] > 0.5 ? 0.9 * dim(i) : 0))
            let invOn = model.values[P.loop(i, P.invert)] > 0.5
            for a in LEDSim.arcLEDs(r: LEDSim.invR, from: t + 20, to: t + 53, density) {
                dots.append(LEDDot(r: LEDSim.invR, deg: a, color: col, b: invOn ? 0.85 * dim(i) : 0))
            }

            // EFFECTS ring: each effect is a group of lit LEDs (dim when bypassed)
            let fx = i < effects.count ? effects[i] : []
            for a in LEDSim.arcLEDs(r: LEDSim.fxR, from: t - 54, to: t + 54, density) {
                var b = 0.0
                for spot in spots where spot.contains(Deck.pt(LEDSim.fxR, a)) {
                    if case .chip(let li, let id) = spot.kind, li == i {
                        b = (fx.first(where: { $0.id == id })?.bypassed ?? false) ? 0.12 : 0.7
                    }
                }
                dots.append(LEDDot(r: LEDSim.fxR, deg: a, color: col, b: b * dim(i)))
            }
        }

        // Mix pad: a small ring whose sectors show each loop's share; the puck is one white LED
        let g = Map.padGains(model.values[P.padX], model.values[P.padY])
        let gains = [Double(g.0), Double(g.1), Double(g.2)]
        for a in LEDSim.ringAngles(LEDSim.padLEDR, density) {
            var best = 0
            for i in 1..<3 where abs(Deck.wrap(a - Deck.sliceCentre[i])) < abs(Deck.wrap(a - Deck.sliceCentre[best])) {
                best = i
            }
            dots.append(LEDDot(r: LEDSim.padLEDR, deg: a, color: loopColors[best], b: gains[best] * 0.8 * dim(best)))
        }
        let puck = Deck.polar(puckPoint)
        dots.append(LEDDot(r: puck.r, deg: puck.deg, color: .white, b: 0.9))

        render(&ctx, dots)
    }

    /// The outer touch arc of loop i: the value of the parameter on it, in that parameter's loop
    /// colour, clockwise (sends: toward the target). An assigned arc always glows faintly in its
    /// colour, even at zero, so you can see what it holds; a free arc is dark.
    private func outerArc(_ i: Int, _ time: Double) -> [LEDDot] {
        var dots: [LEDDot] = []
        let t = Deck.sliceCentre[i]
        let touching = touches.touchingArc.contains(i)
        let hot = (0..<5).contains { Deck.hot(model.meter(Meter.at(i, $0))) }
        var segments: [(strip: Strip?, from: Double, to: Double)] = []
        for part in arcParts(i) {
            let back = fillsBackward(part.strip, onArc: i)
            segments.append((strip: part.strip, from: back ? part.hi : part.lo, to: back ? part.lo : part.hi))
        }
        if segments.isEmpty { segments = [(nil, t - LEDSim.arcHalf, t + LEDSim.arcHalf)] }
        for seg in segments {
            let angles = LEDSim.arcLEDs(r: LEDSim.outerR, from: seg.from, to: seg.to, density)
            var fill = 0.0
            if let s = seg.strip {
                let v = Double(model.values[s.id])
                fill = s.inverted ? 1 - v : v
            }
            let lv = LEDSim.bar(count: angles.count, fill: fill)
            let n = max(1, angles.count - 1)
            for (k, a) in angles.enumerated() {
                var b: Double
                var c = seg.strip.map { loopColors[$0.loop] } ?? loopColors[i]
                if let s = seg.strip {
                    b = max(0.14, lv[k] * (touching ? 1 : 0.85))
                    if s.isSend {
                        // A pulse of light running toward the target loop
                        let phase = (time * 0.9).truncatingRemainder(dividingBy: 1)
                        let dist = abs(Double(k) / Double(n) - phase)
                        b = max(b, 0.45 * max(0, 1 - dist * 7))
                    }
                } else {
                    b = 0                                  // free arc: dark
                }
                if hot && b < 0.3 {                        // close to clipping: unlit LEDs glow red
                    c = .kbHot
                    b = 0.18 + 0.1 * sin(time * 18)
                }
                dots.append(LEDDot(r: LEDSim.outerR, deg: a, color: c, b: b * dim(seg.strip?.loop ?? i)))
            }
        }
        return dots
    }

    /// The outer ring's LEDs face outward: their light spills past the edge of the object onto
    /// the table around it, as a soft coloured halo that fades with distance.
    private func drawTableGlow(_ ctx: inout GraphicsContext, _ time: Double) {
        let pitch = LEDSim.pitch(density)
        let edge = Deck.size.width / 2            // the object's rim
        let reach: CGFloat = 150                  // how far the light travels on the table
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: 10 + 10 * diffuser))
            l.blendMode = .plusLighter
            for i in 0..<3 {
                for d in outerArc(i, time) where d.b > 0.01 {
                    let half = Double(pitch / LEDSim.outerR) * 90 / .pi * 1.3
                    let wedge = Deck.segment(edge, edge + reach, d.deg - half, d.deg + half)
                    l.fill(wedge, with: .radialGradient(
                        Gradient(colors: [d.color.opacity(min(1, d.b) * 0.55), d.color.opacity(min(1, d.b) * 0.15), .clear]),
                        center: Deck.c, startRadius: edge, endRadius: edge + reach))
                }
            }
        }
    }

    /// Draws LEDs as they'd look: the bare LED body, a diffuser glow, and the emitter itself
    /// (less visible the thicker the diffuser). COB strips are drawn as one continuous line.
    private func render(_ ctx: inout GraphicsContext, _ dots: [LEDDot]) {
        if density == .indirect { renderIndirect(&ctx, dots); return }
        if density == .crack { renderCrack(&ctx, dots); return }
        let cob = density == .cob180
        let pitch = LEDSim.pitch(density)

        func paint(_ c: inout GraphicsContext, _ d: LEDDot, size: CGFloat, _ color: Color) {
            if cob {
                let half = Double(pitch / max(1, d.r)) * 90 / .pi      // half the pitch, in degrees
                c.stroke(Deck.arcPath(d.r, d.deg - half, d.deg + half), with: .color(color),
                         style: StrokeStyle(lineWidth: size * 2, lineCap: .butt))
            } else {
                let p = Deck.pt(d.r, d.deg)
                c.fill(Path(ellipseIn: CGRect(x: p.x - size, y: p.y - size, width: 2 * size, height: 2 * size)),
                       with: .color(color))
            }
        }

        // The LEDs themselves, also when off
        for d in dots { paint(&ctx, d, size: cob ? 4 : 8.5, .white.opacity(cob ? 0.05 : 0.06)) }
        // Light spreading in the diffuser
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: 1.5 + 14 * diffuser))
            l.blendMode = .plusLighter
            for d in dots where d.b > 0.01 {
                paint(&l, d, size: (cob ? 5 : 9) + 6 * diffuser, d.color.opacity(min(1, d.b) * 0.9))
            }
        }
        // The emitters
        let core = 1 - 0.8 * diffuser
        for d in dots where d.b > 0.01 {
            paint(&ctx, d, size: cob ? 1.8 : 4.5, d.color.opacity(min(1, d.b) * core))
            if d.b > 0.55 { paint(&ctx, d, size: cob ? 0.8 : 2, .white.opacity((d.b - 0.55) * 1.6 * core)) }
        }
    }

    /// Side-facing LEDs in a groove: you never see the LEDs, only their light washing across the
    /// groove and catching its far (outer) wall. Values read as soft glowing bands.
    private func renderIndirect(_ ctx: inout GraphicsContext, _ dots: [LEDDot]) {
        let pitch = LEDSim.pitch(density)
        func seg(_ d: LEDDot, spread: Double, dr: CGFloat = 0) -> Path {
            let half = Double(pitch / max(1, d.r)) * 90 / .pi * spread
            return Deck.arcPath(d.r + dr, d.deg - half, d.deg + half)
        }
        // The grooves: a slightly lighter channel with a darker inner wall
        for d in dots {
            ctx.stroke(seg(d, spread: 1), with: .color(.white.opacity(0.035)),
                       style: StrokeStyle(lineWidth: 16, lineCap: .butt))
            ctx.stroke(seg(d, spread: 1, dr: -8), with: .color(.black.opacity(0.6)),
                       style: StrokeStyle(lineWidth: 1.5, lineCap: .butt))
        }
        // Light filling the groove, spread along it
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: 4 + 10 * diffuser))
            l.blendMode = .plusLighter
            for d in dots where d.b > 0.01 {
                l.stroke(seg(d, spread: 1.6), with: .color(d.color.opacity(min(1, d.b) * 0.55)),
                         style: StrokeStyle(lineWidth: 13, lineCap: .round))
            }
        }
        // Where it hits the far wall: a brighter, softer line
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: 1 + 3 * diffuser))
            l.blendMode = .plusLighter
            for d in dots where d.b > 0.01 {
                l.stroke(seg(d, spread: 1.15, dr: 6.5), with: .color(d.color.opacity(min(1, d.b) * 0.7)),
                         style: StrokeStyle(lineWidth: 2.5, lineCap: .butt))
            }
        }
    }

    /// Kintsugi cracks: each level is one fracture around the whole circle, a faint gold seam when
    /// dark. Light under it shows through only where it's lit, glowing along the crack's own
    /// jagged shape and width. Between the levels: solid surface.
    private func renderCrack(_ ctx: inout GraphicsContext, _ dots: [LEDDot]) {
        let pitch = LEDSim.pitch(density)
        let rings = Set(LEDSim.crackRings)
        let seam = Color(red: 0.85, green: 0.72, blue: 0.45)

        // The seams, all the way round, piece by piece so their width can vary
        for R in LEDSim.crackRings {
            let n = max(12, Int((2 * .pi * R / 13).rounded()))
            let step = 360.0 / Double(n)
            for k in 0..<n {
                let a = Double(k) * step
                ctx.stroke(LEDSim.crackPath(R, from: a, to: a + step), with: .color(seam.opacity(0.09)),
                           style: StrokeStyle(lineWidth: LEDSim.crack(R, a + step / 2).w * 0.8,
                                              lineCap: .round, lineJoin: .round))
            }
        }

        func piece(_ d: LEDDot, spread: Double = 1) -> Path {
            let half = Double(pitch / max(1, d.r)) * 90 / .pi * spread
            return LEDSim.crackPath(d.r, from: d.deg - half, to: d.deg + half)
        }
        let lit = dots.filter { $0.b > 0.01 }

        // Light spilling out of the crack
        ctx.drawLayer { l in
            l.addFilter(.blur(radius: 3 + 10 * diffuser))
            l.blendMode = .plusLighter
            for d in lit where rings.contains(d.r) {
                l.stroke(piece(d, spread: 1.05), with: .color(d.color.opacity(min(1, d.b) * 0.6)),
                         style: StrokeStyle(lineWidth: LEDSim.crack(d.r, d.deg).w + 7, lineCap: .round, lineJoin: .round))
            }
        }
        // The crack itself, lit from below
        let core = 1 - 0.5 * diffuser
        for d in lit where rings.contains(d.r) {
            let w = LEDSim.crack(d.r, d.deg).w
            let style = StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round)
            ctx.stroke(piece(d, spread: 1.05), with: .color(d.color.opacity(min(1, d.b) * core)), style: style)
            if d.b > 0.55 {
                ctx.stroke(piece(d, spread: 1.05), with: .color(.white.opacity((d.b - 0.55) * 1.4 * core)),
                           style: StrokeStyle(lineWidth: w * 0.35, lineCap: .round, lineJoin: .round))
            }
        }
        // Anything not on a level (the mix puck) stays a small round light
        for d in lit where !rings.contains(d.r) {
            let p = Deck.pt(d.r, d.deg)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)),
                     with: .color(d.color.opacity(min(1, d.b))))
        }
    }

    // MARK: Engraved labels (stand-ins for what would be printed on the object)

    /// Printed, backlit labels: 5 mm capitals in a heavy font, inlaid in the top surface with light
    /// behind. Dimly lit normally, bright and glowing when that parameter is on the arc.
    private func labels(_ spots: [Hotspot]) -> some View {
        let size = LEDSim.labelFontSize
        return ZStack(alignment: .topLeading) {
            ForEach(Strip.all) { s in
                let on = isOnArc(s)
                CurvedLabel(text: LEDSim.shortName(s), r: LEDSim.labelRadius(forRow: s.r), mid: s.mid,
                            size: size, color: loopColors[s.loop].opacity((on ? 1 : 0.38) * dim(s.loop)),
                            weight: .heavy)
                    .shadow(color: loopColors[s.loop].opacity(on ? 0.9 : 0), radius: on ? 5 : 0)
            }
            ForEach(0..<3, id: \.self) { i in
                let t = Deck.sliceCentre[i]
                let faint = loopColors[i].opacity(0.38 * dim(i))
                Text(loopNames[i])
                    .font(.system(size: size * 0.8, weight: .heavy, design: .monospaced))
                    .foregroundStyle(loopColors[i].opacity(isOff(i) ? 0.35 : 0.9))
                    .position(Deck.pt(28, t))
                CurvedLabel(text: "ON", r: 316, mid: t, size: size, color: faint, weight: .heavy)
                CurvedLabel(text: "12dB", r: 233, mid: t, size: size, color: faint, weight: .heavy)
                CurvedLabel(text: "INV", r: 97, mid: t + 36, size: size, color: faint, weight: .heavy)
            }
        }
        .frame(width: Deck.size.width, height: Deck.size.height)
        .allowsHitTesting(false)
    }
}

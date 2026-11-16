import SwiftUI
import Foundation
import Combine

// Shared by the app and the AUv3 plugin.

let loopNames = ["A", "B", "C"]
let loopColors: [Color] = [
    Color(red: 0.25, green: 0.84, blue: 0.82),   // A teal
    Color(red: 0.58, green: 0.46, blue: 1.00),   // B violet
    Color(red: 0.62, green: 0.76, blue: 0.98),   // C ice blue
]
/// Pale, silvery versions of the loop colours: outlines and fills.
let loopSilver: [Color] = [
    Color(red: 0.80, green: 0.95, blue: 0.94),
    Color(red: 0.86, green: 0.82, blue: 1.00),
    Color(red: 0.88, green: 0.92, blue: 0.99),
]

extension Color {
    static let kbBackground = Color.black
    static let kbPanel = Color(red: 0.05, green: 0.05, blue: 0.07)
    static let kbSilver = Color(red: 0.86, green: 0.86, blue: 0.89)
    static let kbHot = Color(red: 1.00, green: 0.24, blue: 0.18)
    static let kbHotYellow = Color(red: 1.00, green: 0.86, blue: 0.25)
}

extension View {
    func panelStyle() -> some View {
        self.padding(12)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.kbPanel))
    }
}

nonisolated enum KnobFormat {
    case gain, makeup, hpf, lpf, phase, fb

    func text(_ v: Float) -> String {
        switch self {
        case .gain: return Self.db(Map.gain(v))
        case .makeup: return Self.db(Map.makeup(v))
        case .fb: return v < 0.001 ? "off" : String(format: "%.0f%%", Map.fb(v) * 100)
        case .hpf: return v < 0.001 ? "off" : Self.hz(Map.hpf(v))
        case .lpf: return v > 0.999 ? "off" : Self.hz(Map.lpf(v))
        case .phase: return v < 0.001 ? "off" : Self.hz(Map.phaseHz(v))
        }
    }

    /// Which format a parameter address uses (for the names hosts like AUM display).
    static func forAddress(_ a: Int) -> KnobFormat? {
        if a >= P.fb(0, 0) && a <= P.fb(2, 2) { return .fb }
        if a == P.dry || a == P.master || a == P.wet { return .gain }
        if a == P.padX || a == P.padY { return nil }
        if a < P.fb(0, 0) {
            switch a % P.perLoop {
            case P.pre, P.mix: return .gain
            case P.hpf: return .hpf
            case P.lpf: return .lpf
            case P.makeup: return .makeup
            case P.phase: return .phase
            default: return nil
            }
        }
        return nil
    }

    private static func db(_ g: Float) -> String {
        g < 0.001 ? "-∞ dB" : String(format: "%+.1f dB", 20 * log10f(g))
    }

    private static func hz(_ f: Float) -> String {
        f >= 1000 ? String(format: "%.1f kHz", f / 1000) : String(format: "%.0f Hz", f)
    }
}

/// Anything that can drive the Klein Bottle controls: the app's engine or the plugin.
@MainActor
protocol KleinControlling: ObservableObject {
    var values: [Float] { get }
    var momentary: [Bool] { get set }
    func set(_ i: Int, _ v: Float)
    func ping()
    func panic()
    /// Current level at a meter point (see `Meter`), 0...1+ (1 = full scale).
    func meter(_ i: Int) -> Float
}

extension KleinControlling {
    func toggleValue(_ i: Int) { set(i, values[i] > 0.5 ? 0 : 1) }
}

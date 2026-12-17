import Foundation

/// Maps a user-facing volume level (0...1) to a linear gain (0...1).
///
/// The software path can only *attenuate*: gain never exceeds 1.0 (unity), so the
/// loudest this app can ever be is exactly what the Scarlett's hardware knob already
/// produces with the app turned off.
public enum VolumeCurve {
    /// Level 1/steps maps to roughly this many dB; level 0 is true silence.
    public static let floorDB: Double = -50
    /// Matches the 16 steps of the macOS volume keys.
    public static let steps = 16
    /// Shift+Option+volume key gives quarter steps, as macOS does.
    public static let fineSteps = 64

    public static func clamp(_ level: Double) -> Double {
        guard level.isFinite else { return 0 }
        return min(max(level, 0), 1)
    }

    /// dB-linear taper: level 1 → 0 dB, level 0.5 → -25 dB, level 0 → silence.
    public static func gain(forLevel level: Double) -> Float {
        let v = clamp(level)
        if v <= 0 { return 0 }
        return Float(pow(10, floorDB * (1 - v) / 20))
    }

    /// nil means silence (-inf dB).
    public static func decibels(forLevel level: Double) -> Double? {
        let v = clamp(level)
        return v <= 0 ? nil : floorDB * (1 - v)
    }

    /// One volume-key press: snap to the step grid, then move one step.
    public static func step(_ level: Double, up: Bool, fine: Bool) -> Double {
        let count = Double(fine ? fineSteps : steps)
        let current = (clamp(level) * count).rounded()
        return clamp((current + (up ? 1 : -1)) / count)
    }

    public static func describe(level: Double, muted: Bool) -> String {
        if muted { return "Muted" }
        let pct = Int((clamp(level) * 100).rounded())
        guard let db = decibels(forLevel: level) else { return "\(pct)% (silent)" }
        return String(format: "%d%% (%.1f dB)", pct, db)
    }
}

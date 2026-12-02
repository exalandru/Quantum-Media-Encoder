import Foundation

/// The one place numbers become text in anything a user can read (error descriptions, events, the UI).
/// No raw floating-point value ever reaches a message: durations are `50.279 s`, differences are whole
/// milliseconds, frame rates are `29.97 fps`, large counts carry thousands separators.
public enum Readable {
    private static func trimmed(_ value: Double, decimals: Int) -> String {
        var text = String(format: "%.\(decimals)f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }

    /// `50.279 s` (three decimals, always). Non-finite values read "unknown".
    public static func seconds(_ value: Double) -> String {
        value.isFinite ? String(format: "%.3f s", value) : "unknown"
    }

    /// A time difference in whole milliseconds: `44 ms`; anything between 0 and 1 ms reads `under 1 ms`.
    public static func milliseconds(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "unknown" }
        let ms = abs(seconds) * 1000
        if ms > 0, ms < 0.5 { return "under 1 ms" }
        return "\(Int(ms.rounded())) ms"
    }

    /// `29.97 fps`, `25 fps`, `23.976 fps`: up to three decimals, trailing zeros dropped.
    public static func fps(_ value: Double) -> String {
        value.isFinite ? "\(trimmed(value, decimals: 3)) fps" : "unknown frame rate"
    }

    /// `1,259` (comma thousands separators, whatever the system locale: messages are English).
    public static func count(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// Same as `count` for a possibly fractional frame count that is conceptually whole.
    public static func count(_ value: Double) -> String {
        value.isFinite ? count(Int(value.rounded())) : "unknown"
    }

    /// `10.5 Mb/s`.
    public static func mbps(_ value: Double) -> String {
        value.isFinite ? "\(trimmed(value, decimals: 2)) Mb/s" : "unknown bitrate"
    }

    /// `48 kHz`, `44.1 kHz`; below 1 kHz plain Hz.
    public static func hertz(_ value: Double) -> String {
        guard value.isFinite else { return "unknown rate" }
        return value >= 1000 ? "\(trimmed(value / 1000, decimals: 3)) kHz" : "\(trimmed(value, decimals: 1)) Hz"
    }

    /// `1.2 GB`, `20 MB`: decimal units, one decimal at most.
    public static func bytes(_ value: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var size = Double(max(value, 0))
        var unit = 0
        while size >= 1000, unit < units.count - 1 { size /= 1000; unit += 1 }
        return unit == 0 ? "\(Int(size)) B" : "\(trimmed(size, decimals: 1)) \(units[unit])"
    }

    /// "44 ms shorter than the source" / "12 ms longer than the source".
    public static func difference(_ delta: Double, against reference: String = "the source") -> String {
        let magnitude = milliseconds(delta)
        if delta < 0 { return "\(magnitude) shorter than \(reference)" }
        if delta > 0 { return "\(magnitude) longer than \(reference)" }
        return "the same length as \(reference)"
    }
}

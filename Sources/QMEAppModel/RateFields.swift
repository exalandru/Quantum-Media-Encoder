import Foundation
import QMECore

/// The Bitrate / Keyframe fields of the inspector: what the user typed → settings, and the AUTO value the
/// engine would write for this job, shown as the placeholder ("auto · 10.5").
public enum RateFields {
    /// Outcome of reading a field's text.
    public enum Entry: Equatable, Sendable {
        /// Empty = auto.
        case auto
        case value(Double)
        /// Not a number (letters, "1e3", "inf"): the edit is ignored, the field keeps what the user typed.
        case invalid
    }

    /// Accepts "12", "10.5", "10,5" (comma as decimal mark). Range is NOT checked here: an out-of-range value is
    /// stored and refused by `JobValidation`, like every other numeric field.
    public static func parse(_ text: String) -> Entry {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if t.isEmpty { return .auto }
        guard let v = Double(t), v.isFinite, !t.contains("e"), !t.contains("E") else { return .invalid }
        return .value(v)
    }

    /// The text of a stored value: whole numbers without a decimal point, otherwise up to two decimals.
    public static func text(_ value: Double?) -> String {
        guard let v = value, v.isFinite else { return "" }
        if v == v.rounded(), abs(v) < 1_000_000 { return String(Int(v)) }
        return Readable.mbps(v).replacingOccurrences(of: " Mb/s", with: "")
    }

    /// The frame rate the engine will encode at: the conform rate (matched to its exact value), else the
    /// source's nominal rate, else 30 (same order as `Pipeline`).
    public static func outputFPS(conformFPS: Double?, sourceFPS: Double?) -> Double {
        if let c = conformFPS { return ConformRate(fps: c)?.fps ?? c }
        return sourceFPS ?? 30
    }

    /// The engine's auto bitrate (Mb/s) for this job's OUTPUT size and rate. Nil for ProRes / copy, or while the
    /// source size is unknown.
    public static func autoBitrate(settings s: JobSettings, sourceWidth: Int?, sourceHeight: Int?, sourceFPS: Double?) -> Double? {
        guard s.hasRateControl,
              let size = GeometryRules.outputSize(s.geometry, sourceWidth: sourceWidth, sourceHeight: sourceHeight) else { return nil }
        return RateControl.autoBitrateMbps(codec: s.codec, width: size.width, height: size.height,
                                           fps: outputFPS(conformFPS: s.conformFPS, sourceFPS: sourceFPS))
    }

    /// "auto · 10.5", or plain "auto" while the number cannot be known yet.
    public static func bitratePlaceholder(settings s: JobSettings, sourceWidth: Int?, sourceHeight: Int?, sourceFPS: Double?) -> String {
        guard let v = autoBitrate(settings: s, sourceWidth: sourceWidth, sourceHeight: sourceHeight, sourceFPS: sourceFPS) else { return "auto" }
        return "auto · " + text(v)
    }

    /// "auto · 2" (seconds).
    public static var keyframePlaceholder: String { "auto · " + text(RateControl.autoKeyframeSeconds) }

    public static let proResHint = "ProRes has a fixed data rate per resolution."

    /// "12 Mb/s": the card tag of a fixed bitrate (nil when auto or when the codec has no rate control).
    public static func fixedBitrateTag(_ s: JobSettings) -> String? {
        guard s.hasRateControl, let b = s.bitrateMbps, b.isFinite else { return nil }
        return Readable.mbps(b)
    }

    /// "key frame every 1 s" tag of a fixed interval.
    public static func fixedKeyframeTag(_ s: JobSettings) -> String? {
        guard s.hasRateControl, let k = s.keyframeIntervalSeconds, k.isFinite else { return nil }
        return "keyframe every " + text(k) + " s"
    }

    /// The measured bitrate of a finished H.264 / HEVC file, as the done card shows it ("10.7 Mb/s").
    public static func measuredBitrateTag(_ measured: Double?) -> String? {
        guard let m = measured, m.isFinite, m > 0 else { return nil }
        return Readable.mbps(m)
    }
}

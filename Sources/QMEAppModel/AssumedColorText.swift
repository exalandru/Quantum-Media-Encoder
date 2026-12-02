import Foundation
import QMECore

/// What the card tag and the inspector summary say about colour the engine ASSUMES. The values come from the
/// probe report (`assumedColorFields`, `assumedColorValues`, `assumedColorLabel`): the app never re-derives
/// the height rule.
public enum AssumedColorText {
    /// The probe's assumed fields minus those the job's own settings declare (a declared field is never assumed).
    public static func fields(report: ProbeReport?, declared t: ColorTags) -> [String] {
        guard let r = report else { return [] }
        return r.assumedColorFields.filter { field in
            switch field {
            case "primaries": return t.primaries == nil
            case "transfer": return t.transfer == nil
            case "matrix": return t.matrix == nil
            default: return true
            }
        }
    }

    /// "BT.601" / "BT.709" for the fields still assumed, else nil.
    public static func standard(report: ProbeReport?, declared: ColorTags) -> String? {
        guard let r = report, !fields(report: r, declared: declared).isEmpty else { return nil }
        return r.assumedColorLabel
    }

    /// Card tag: "assumed BT.601".
    public static func tag(report: ProbeReport?, declared: ColorTags) -> String? {
        standard(report: report, declared: declared).map { "assumed \($0)" }
    }

    /// Inspector summary: "assumed bt601 · tv" (lowercase, like the other summaries).
    public static func summary(report: ProbeReport?, declared: ColorTags) -> String? {
        guard let s = standard(report: report, declared: declared) else { return nil }
        let range = report?.range == "full" ? "pc" : "tv"
        return "assumed \(s.replacingOccurrences(of: ".", with: "").lowercased()) · \(range)"
    }

    /// The primaries the output will carry when the source declares none (from the probe's assumed values).
    public static func assumedPrimaries(report: ProbeReport?, declared: ColorTags) -> String? {
        guard let r = report, fields(report: r, declared: declared).contains("primaries") else { return nil }
        return r.assumedColorValues["primaries"]
    }
}

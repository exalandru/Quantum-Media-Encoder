import Foundation
import QMECore

/// Errors and refusals in plain language, as shown on the card. No raw numbers, no internal identifiers.
public enum Plain {
    /// The source is not where the queue remembers it.
    public static func missingSource(path: String) -> String {
        "The source file is missing: nothing exists at \(path). It may have been moved, renamed, or its drive is not connected."
    }

    public static func probeFailure(_ error: Error, sourcePath: String? = nil, sourceExists: Bool = true) -> String {
        if !sourceExists, let path = sourcePath { return missingSource(path: path) + " Nothing will be written." }
        if let e = error as? ProbeError {
            switch e {
            case .unsupportedContainer(let ext): return "“.\(ext)” files are not supported in this version. Nothing will be written."
            case .noVideoTrack: return "No video track found in this file. Nothing will be written."
            case .unreadableAsset(let m): return "macOS cannot read this file (\(m)). Nothing will be written."
            }
        }
        return "Could not inspect this file: \(error.localizedDescription)"
    }

    public static func refusal(_ report: ProbeReport) -> String {
        if report.warnings.contains(where: { $0.hasPrefix("HDR") }) {
            return "HDR source — not supported in this version. Nothing will be written."
        }
        return (report.warnings.first ?? "Not supported in this version") + ". Nothing will be written."
    }

    public static func convertFailure(_ error: Error, sourcePath: String? = nil, sourceExists: Bool = true) -> String {
        if let e = error as? PipelineError, e == .cancelled { return "Cancelled. Nothing was written." }
        if !sourceExists, let path = sourcePath { return missingSource(path: path) + " Nothing was written." }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

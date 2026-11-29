import SwiftUI
import QMECore

enum JobState: Equatable {
    case queued, probing, waiting, running, done, failed, refused
    var isFinished: Bool { self == .done || self == .failed || self == .refused }
}

@MainActor
@Observable
final class Job: Identifiable {
    let id = UUID()
    let url: URL
    var state: JobState = .queued
    var report: ProbeReport?
    var presetID: String
    var settings: JobSettings
    /// nil = next to the source.
    var destinationFolder: URL?
    var thumbnail: NSImage?
    var progress = 0.0
    var realtime: Double?
    var secondsLeft: Double?
    var reason: String?
    var framesVerified: Int?
    var outputURL: URL?
    var outputBytes: Int64?
    var startedAt: Date?

    init(url: URL, preset: Preset, destinationFolder: URL? = nil) {
        self.url = url
        self.presetID = preset.id
        self.settings = preset.settings
        self.destinationFolder = destinationFolder
    }

    var preset: Preset { Preset.find(presetID) }
    var isModified: Bool { settings != preset.settings }
    var isEditable: Bool { state == .waiting || state == .probing || state == .queued }
    var name: String { url.lastPathComponent }
    var durationSeconds: Double? { report?.duration }

    /// Colour fields the engine will assume as BT.709 for this job: missing in the
    /// source (probe, HD only) and not declared by the job's settings.
    var assumedColorFields: [String] {
        guard let r = report else { return [] }
        let t = settings.colorTags
        return r.assumedColorFields.filter { field in
            switch field {
            case "primaries": return t.primaries == nil
            case "transfer": return t.transfer == nil
            case "matrix": return t.matrix == nil
            default: return true
            }
        }
    }

    /// Effective colour tags written to the output: recipe override, else the
    /// source's own, else BT.709 when the engine assumes it.
    var effectiveColorSummary: String? {
        guard let r = report else { return nil }
        let assumedPrimaries = assumedColorFields.contains("primaries")
            ? kCVImageBufferColorPrimaries_ITU_R_709_2 as String : nil
        let p = settings.colorTags.primaries ?? r.primaries ?? assumedPrimaries
        guard let p else { return nil }
        return "\(Fmt.shortPrimaries(p)) · \(r.range == "full" ? "pc" : "tv")"
    }

    var plannedOutput: URL {
        OutputNaming.plannedURL(source: url, folder: destinationFolder, settings: settings)
    }

    var destinationLabel: String {
        destinationFolder?.path ?? "next to source"
    }
}

import SwiftUI
import QMECore
import QMEAppModel

@MainActor
@Observable
final class Job: Identifiable {
    let id: UUID
    let url: URL
    var state: JobState = .queued
    var report: ProbeReport?
    var presetID: String
    /// Name of the preset when it was applied; shown as "<name> (deleted)" once the preset is gone.
    var presetName: String
    var presetDeleted = false
    /// Settings of the preset at the time it was applied: "modified" is measured against this.
    var presetBaseline: JobSettings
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
    /// Per-job cut (seconds from the first frame). Never part of the settings or of a preset.
    var trim: TrimRange?
    /// ~10 frames across the source for the trim bar (not persisted; generated on demand, bounded).
    var filmstrip: [NSImage] = []
    var filmstripRequested = false
    /// Facts of a finished run (persisted) shown on the card.
    var conformDropped: Int?
    var conformDuplicated: Int?
    var videoCopied = false
    var audioTranscoded = false
    var measuredBitrateMbps: Double?
    /// The engine's events of the last run (persisted, bounded). Empty until the job has run.
    var events: [PipelineEvent] = []

    init(url: URL, preset: Preset, destinationFolder: URL? = nil) {
        self.id = UUID()
        self.url = url
        self.presetID = preset.id
        self.presetName = preset.name
        self.presetBaseline = preset.settings
        self.settings = preset.settings
        self.destinationFolder = destinationFolder
    }

    /// Restores a job from the persisted queue (probe report and thumbnail come back through the scheduler).
    init(restored r: RestoredJob, library: PresetLibrary) {
        let s = r.job
        self.id = s.id
        self.url = URL(fileURLWithPath: s.sourcePath)
        self.state = s.state
        self.reason = s.reason
        self.presetID = s.presetID
        let resolved = library.resolve(id: s.presetID, storedName: s.presetName)
        self.presetName = resolved.name
        self.presetDeleted = resolved.deleted
        self.presetBaseline = s.presetBaseline
        self.settings = s.settings
        self.destinationFolder = s.destinationPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        self.framesVerified = s.framesVerified
        self.outputURL = s.outputPath.map { URL(fileURLWithPath: $0) }
        self.outputBytes = s.outputBytes
        self.realtime = s.realtime
        self.trim = s.trim
        self.conformDropped = s.conformDropped
        self.conformDuplicated = s.conformDuplicated
        self.videoCopied = s.videoCopied ?? false
        self.audioTranscoded = s.audioTranscoded ?? false
        self.measuredBitrateMbps = s.measuredBitrateMbps
        self.events = s.events ?? []
        if s.state == .done { progress = 1 }
    }

    var stored: StoredJob {
        StoredJob(id: id, sourcePath: url.path, presetID: presetID, presetName: presetName, presetBaseline: presetBaseline,
                  settings: settings, destinationPath: destinationFolder?.path, state: state, reason: reason,
                  framesVerified: framesVerified, outputPath: outputURL?.path, outputBytes: outputBytes, realtime: realtime,
                  trim: trim, conformDropped: conformDropped, conformDuplicated: conformDuplicated,
                  videoCopied: videoCopied, audioTranscoded: audioTranscoded,
                  measuredBitrateMbps: measuredBitrateMbps, events: events.isEmpty ? nil : Diagnostics.bounded(events))
    }

    /// Estimated encode time of a waiting job from the measured speed of finished jobs of its kind; nil without one.
    func estimatedSeconds(_ samples: [TimeEstimate.Sample]) -> Double? {
        TimeEstimate.waitingSeconds(duration: report?.duration, trim: trim, settings: settings, samples: samples)
    }

    var presetLabel: String { presetDeleted ? presetName + " (deleted)" : presetName }
    var isModified: Bool { settings != presetBaseline }

    /// The engine recipe, with the probed source size filling empty width/height.
    var recipe: Recipe {
        settings.recipe(sourceWidth: report?.width, sourceHeight: report?.height, trim: trim, sourceDuration: report?.duration)
    }

    /// ProRes 4444 / 4444 XQ from a source with transparency: the output is opaque (v1 does not carry alpha).
    var transparencyWarning: String? {
        AlphaPolicy.warnsTransparencyLost(sourceHasAlpha: report?.hasAlpha ?? false, codec: settings.codec,
                                          copyVideo: settings.copyVideo) ? AlphaPolicy.transparencyNotKept : nil
    }

    var sourceFacts: SourceFacts? { report.map(SourceFacts.init) }

    /// Everything the engine would refuse for this job (empty = runnable). Needs the probe report for the source facts.
    var issues: [JobIssue] { JobValidation.issues(settings: settings, trim: trim, source: sourceFacts) }
    var trimIssue: JobIssue? { issues.first(where: \.isTrim) }
    /// The job is waiting but must be fixed first: the queue skips it.
    var needsFix: Bool { isEditable && report != nil && !issues.isEmpty }
    /// Nominal source frame rate used for the frame grid.
    var gridFPS: Double? { report?.fps }

    /// "source size", "1920×1080 fit", "1900×1060 crop".
    var outputSizeLabel: String {
        GeometryRules.label(settings.geometry, sourceWidth: report?.width, sourceHeight: report?.height)
    }

    /// Why the engine would refuse this geometry (nil when fine or the source is not probed yet).
    var geometryProblem: String? {
        guard let r = report else { return nil }
        return GeometryRules.validate(settings.geometry, sourceWidth: r.width, sourceHeight: r.height, chroma: settings.codec.chroma)
    }
    var isEditable: Bool { state == .waiting || state == .probing || state == .queued }
    var name: String { url.lastPathComponent }
    var durationSeconds: Double? { report?.duration }

    /// Colour fields the engine will assume: missing in the source and not declared by the job's settings.
    var assumedColorFields: [String] { AssumedColorText.fields(report: report, declared: settings.colorTags) }

    /// "assumed BT.601" / "assumed BT.709" from what the probe assumed (nil when nothing is).
    var assumedTagText: String? { AssumedColorText.tag(report: report, declared: settings.colorTags) }

    /// Effective colour tags written to the output: recipe override, else the source's own, else what the
    /// engine assumes (per the probe: BT.709 for HD, BT.601 for SD).
    var effectiveColorSummary: String? {
        guard let r = report else { return nil }
        let p = settings.colorTags.primaries ?? r.primaries ?? AssumedColorText.assumedPrimaries(report: r, declared: settings.colorTags)
        guard let p else { return nil }
        return "\(Fmt.shortPrimaries(p)) · \(r.range == "full" ? "pc" : "tv")"
    }

    /// Placeholders of the Bitrate / Keyframe fields: the engine's AUTO values for this job's output.
    var bitratePlaceholder: String {
        RateFields.bitratePlaceholder(settings: settings, sourceWidth: report?.width, sourceHeight: report?.height, sourceFPS: report?.fps)
    }

    var diagnosticsInput: Diagnostics.Input {
        Diagnostics.Input(fileName: name, sourcePath: url.path, presetName: presetLabel + (isModified ? " (modified)" : ""),
                          settings: settings, state: state, reason: reason, events: events,
                          appVersion: (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev",
                          osVersion: Diagnostics.osVersionText(ProcessInfo.processInfo.operatingSystemVersion))
    }

    var plannedOutput: URL {
        OutputNaming.plannedURL(source: url, folder: destinationFolder, settings: settings)
    }

    var destinationLabel: String {
        destinationFolder?.path ?? "next to source"
    }
}

import Foundation
import QMECore

/// The per-job Diagnostics sheet: what is persisted, how the pipeline strip is derived from the engine's
/// events, and the plain-text export. All pure.
public enum Diagnostics {
    /// A job keeps the events of its LAST run only, and at most this many (the newest).
    public static let eventCap = 200

    public static func bounded(_ events: [PipelineEvent]) -> [PipelineEvent] {
        events.count <= eventCap ? events : Array(events.suffix(eventCap))
    }

    /// The engine's job warnings as log lines of the publish stage (the last stage of a finished job), each
    /// prefixed "Warning: ", in the engine's order. Empty and blank warnings are left out.
    public static func warningEvents(_ warnings: [String], at date: Date = Date()) -> [PipelineEvent] {
        warnings
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { PipelineEvent(date: date, stage: .publish, message: "Warning: \($0)") }
    }

    /// The order a successful job passes the stages in (measured in R1a): this is the order of the strip.
    public static let runOrder: [PipelineEvent.Stage] = [.probe, .plan, .filter, .write, .encode, .read, .verify, .publish]

    public enum StageState: Equatable, Sendable {
        case passed, failed, notReached
        /// A finished job that never needed the stage (e.g. no filter chain for a copy).
        case notUsed
    }

    public struct StageStatus: Equatable, Sendable {
        public var stage: PipelineEvent.Stage
        public var state: StageState
        public init(stage: PipelineEvent.Stage, state: StageState) { self.stage = stage; self.state = state }

        /// "probe ✓", "encode ✕", "verify not reached".
        public var text: String {
            switch state {
            case .passed: "\(stage.rawValue) ✓"
            case .failed: "\(stage.rawValue) ✕"
            case .notReached: "\(stage.rawValue) not reached"
            case .notUsed: "\(stage.rawValue) not used"
            }
        }
    }

    /// The stage the failure belongs to: the stage of the engine's `Failed:` event, else the last stage reached.
    public static func failedStage(events: [PipelineEvent], state: JobState) -> PipelineEvent.Stage? {
        guard state == .failed || state == .refused else { return nil }
        return events.last(where: { $0.message.hasPrefix("Failed:") })?.stage ?? events.last?.stage
    }

    /// The last stage that logged anything.
    public static func stageReached(events: [PipelineEvent]) -> PipelineEvent.Stage? { events.last?.stage }

    /// A failed job's strip reads left to right as what happened: the stages that ran (✓), then the one that
    /// failed (✕), then the ones never reached. The failing stage closes the run even when a later stage in
    /// `runOrder` had already logged (the encoder is configured before the writer's first write fails), so a
    /// ✓ never follows the ✕.
    public static func strip(events: [PipelineEvent], state: JobState) -> [StageStatus] {
        let seen = Set(events.map(\.stage))
        guard let failed = failedStage(events: events, state: state) else {
            return runOrder.map { stage in
                if seen.contains(stage) { return StageStatus(stage: stage, state: .passed) }
                return StageStatus(stage: stage, state: state == .done ? .notUsed : .notReached)
            }
        }
        let ran = runOrder.filter { $0 != failed && seen.contains($0) }
        let rest = runOrder.filter { $0 != failed && !seen.contains($0) }
        return ran.map { StageStatus(stage: $0, state: .passed) }
            + [StageStatus(stage: failed, state: .failed)]
            + rest.map { StageStatus(stage: $0, state: .notReached) }
    }

    public static func stateWord(_ state: JobState) -> String {
        switch state {
        case .done: "done"
        case .failed: "failed"
        case .refused: "refused"
        case .running: "running"
        default: "waiting"
        }
    }

    /// The parts of the sheet's status line, in order: "failed · <error>" (the state, with the error for a failed
    /// job), "stage: <stage reached>", the time of the last event. Parts that are unknown are left out.
    public static func statusParts(state: JobState, reason: String?, events: [PipelineEvent], timeZone: TimeZone = .current) -> [String] {
        var parts = [stateWord(state)]
        if state == .failed || state == .refused, let r = reason, !r.isEmpty { parts[0] += " · " + r }
        if let stage = failedStage(events: events, state: state) ?? stageReached(events: events) {
            parts.append("stage: \(stage.rawValue)")
        }
        if let last = events.last { parts.append(clock(last.date, timeZone: timeZone)) }
        return parts
    }

    public static func clock(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    /// One log line: "12:41:02 encode  the message". Whole seconds only: queue.json stores event times as ISO-8601
    /// seconds, so a fraction would be a made-up zero after a relaunch.
    public static func logLine(_ e: PipelineEvent, timeZone: TimeZone = .current) -> String {
        let stage = e.stage.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)
        return "\(clock(e.date, timeZone: timeZone)) \(stage) \(e.message)"
    }

    public static func hint(state: JobState) -> String {
        switch state {
        case .failed:
            return "A failed job never leaves a plausible-looking final file; the log says what happened to the .part file. Fix the cause, then Retry: it starts the encode again from the beginning."
        case .done:
            return "This is the engine's log of the last run, as it was written."
        default:
            return "There is no log until the job has run."
        }
    }

    /// Everything the export needs; the sheet builds it from a job.
    public struct Input: Sendable {
        public var fileName: String
        public var sourcePath: String
        public var presetName: String
        public var settings: JobSettings
        public var state: JobState
        public var reason: String?
        public var events: [PipelineEvent]
        public var appVersion: String
        public var osVersion: String
        public init(fileName: String, sourcePath: String, presetName: String, settings: JobSettings, state: JobState,
                    reason: String?, events: [PipelineEvent], appVersion: String, osVersion: String) {
            self.fileName = fileName; self.sourcePath = sourcePath; self.presetName = presetName; self.settings = settings
            self.state = state; self.reason = reason; self.events = events; self.appVersion = appVersion; self.osVersion = osVersion
        }
    }

    /// "macOS 27.2" / "macOS 14.5.1".
    public static func osVersionText(_ v: OperatingSystemVersion) -> String {
        "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
    }

    /// "H.264 · MP4 · audio copy · size source size · bitrate auto · keyframe auto" — facts of the settings.
    public static func settingsSummary(_ s: JobSettings) -> String {
        var parts: [String] = []
        if s.copyVideo {
            parts.append("Copy video · \(s.container.label)")
        } else {
            parts.append("\(s.codec.label) · \(s.container.label)")
            parts.append("size: " + GeometryRules.label(s.geometry, sourceWidth: nil, sourceHeight: nil))
            if let f = s.conformFPS { parts.append("\(FrameRates.label(f)) fps constant") }
            if s.hasRateControl {
                parts.append("bitrate: " + (s.bitrateMbps.map { Readable.mbps($0) } ?? "auto"))
                parts.append("keyframe: " + (s.keyframeIntervalSeconds.map { RateFields.text($0) + " s" } ?? "auto"))
            }
            if s.colorTags.hasAny { parts.append("colour tags declared") }
        }
        switch s.audio {
        case .passthrough: parts.append("audio: copy")
        case .none: parts.append("audio: none")
        case .aac(let b): parts.append("audio: AAC \(b / 1000)k")
        }
        return parts.joined(separator: " · ")
    }

    /// Plain text for the pasteboard.
    public static func text(_ i: Input, timeZone: TimeZone = .current) -> String {
        var lines: [String] = []
        lines.append("Quantum Media Encoder — diagnostics")
        lines.append("App: QME \(i.appVersion) · \(i.osVersion)")
        lines.append("File: \(i.fileName)")
        lines.append("Source: \(i.sourcePath)")
        lines.append("Preset: \(i.presetName)")
        lines.append("Settings: \(settingsSummary(i.settings))")
        lines.append("State: \(stateWord(i.state))")
        if let r = i.reason, !r.isEmpty { lines.append("Error: \(r)") }
        if let stage = failedStage(events: i.events, state: i.state) ?? stageReached(events: i.events) {
            lines.append("Stage reached: \(stage.rawValue)")
        }
        if !i.events.isEmpty {
            lines.append("Pipeline: " + strip(events: i.events, state: i.state).map(\.text).joined(separator: " · "))
        }
        lines.append("")
        lines.append("Events (\(i.events.count)):")
        if i.events.isEmpty { lines.append("(none recorded)") }
        lines.append(contentsOf: i.events.map { logLine($0, timeZone: timeZone) })
        return lines.joined(separator: "\n") + "\n"
    }
}

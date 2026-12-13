import Foundation
import QMECore

/// One job as written to `queue.json`. Probe reports and thumbnails are NOT stored (re-derived at launch).
public struct StoredJob: Codable, Equatable, Sendable {
    public var id: UUID
    public var sourcePath: String
    public var presetID: String
    public var presetName: String
    public var presetBaseline: JobSettings
    public var settings: JobSettings
    public var destinationPath: String?
    public var state: JobState
    public var reason: String?
    public var framesVerified: Int?
    public var outputPath: String?
    public var outputBytes: Int64?
    public var realtime: Double?
    /// Per-job trim (never part of a preset). Absent in files written before E3: no trim.
    public var trim: TrimRange?
    /// Facts of a finished run, shown on the card: conform skipped / held counts, remux, AAC.
    public var conformDropped: Int?
    public var conformDuplicated: Int?
    public var videoCopied: Bool?
    public var audioTranscoded: Bool?
    /// Measured on the finished file (H.264 / HEVC): average video bitrate in Mb/s.
    public var measuredBitrateMbps: Double?
    /// The engine's events of the LAST run (bounded by `Diagnostics.eventCap`). Absent in older files.
    public var events: [PipelineEvent]?

    public init(id: UUID, sourcePath: String, presetID: String, presetName: String, presetBaseline: JobSettings,
                settings: JobSettings, destinationPath: String? = nil, state: JobState, reason: String? = nil,
                framesVerified: Int? = nil, outputPath: String? = nil, outputBytes: Int64? = nil, realtime: Double? = nil,
                trim: TrimRange? = nil, conformDropped: Int? = nil, conformDuplicated: Int? = nil,
                videoCopied: Bool? = nil, audioTranscoded: Bool? = nil,
                measuredBitrateMbps: Double? = nil, events: [PipelineEvent]? = nil) {
        self.id = id; self.sourcePath = sourcePath; self.presetID = presetID; self.presetName = presetName
        self.presetBaseline = presetBaseline; self.settings = settings; self.destinationPath = destinationPath
        self.state = state; self.reason = reason; self.framesVerified = framesVerified
        self.outputPath = outputPath; self.outputBytes = outputBytes; self.realtime = realtime
        self.trim = trim; self.conformDropped = conformDropped; self.conformDuplicated = conformDuplicated
        self.videoCopied = videoCopied; self.audioTranscoded = audioTranscoded
        self.measuredBitrateMbps = measuredBitrateMbps; self.events = events
    }
}

public struct QueueSnapshot: Codable, Equatable, Sendable {
    /// The format version this build writes and understands. A file with a higher one is never touched (`TolerantFileStore`).
    public static let currentVersion = 1
    public var version = QueueSnapshot.currentVersion
    public var jobs: [StoredJob]
    public init(jobs: [StoredJob]) { self.jobs = jobs }
}

public struct RestoredJob: Equatable, Sendable {
    public var job: StoredJob
    /// The source exists: probe it again (report + thumbnail are not persisted).
    public var needsProbe: Bool
    /// Planned output of a run that was interrupted: its `.part` file (exact engine name) may be left over.
    public var interruptedOutput: String?
}

public enum QueueRestore {
    public static let missingSource = "Source file is missing"
    /// Reason of an unfinished job whose source is gone: says what and where.
    public static func missingSourceReason(path: String) -> String { Plain.missingSource(path: path) }

    /// Restore-state mapping. Queue running state is never restored; the user starts the queue.
    /// - running / probing / queued → waiting (re-probed); the run's output path is dropped.
    /// - an unfinished job whose source is gone → failed "Source file is missing".
    /// - done / failed / refused keep their result facts.
    public static func restore(_ snapshot: QueueSnapshot, sourceExists: (String) -> Bool) -> [RestoredJob] {
        snapshot.jobs.map { stored in
            var job = stored
            let exists = sourceExists(stored.sourcePath)
            var interrupted: String?
            switch stored.state {
            case .queued, .probing, .waiting, .running:
                if stored.state == .running { interrupted = stored.outputPath }
                job.outputPath = nil
                job.realtime = nil
                job.events = nil          // a run that never finished has no log worth keeping
                if exists {
                    job.state = .waiting
                    job.reason = nil
                } else {
                    job.state = .failed
                    job.reason = missingSourceReason(path: stored.sourcePath)
                }
            case .done, .failed, .refused:
                break
            }
            return RestoredJob(job: job, needsProbe: exists, interruptedOutput: interrupted)
        }
    }
}

public enum StaleOutput {
    /// Mirror of the engine's `.part` name: `<name>.part.<ext>` next to the destination.
    public static func partPath(forOutput path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let name = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent().appendingPathComponent("\(name).part.\(url.pathExtension)").path
    }

    /// Deletes the engine's part file of `output` (exact name `<name>.part.<ext>`) when it is a regular file.
    /// Nothing else is ever touched.
    @discardableResult
    public static func removePart(forOutput output: String, fileManager fm: FileManager = .default) -> Bool {
        let partPath = Self.partPath(forOutput: output)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: partPath, isDirectory: &isDir), !isDir.boolValue else { return false }
        return (try? fm.removeItem(atPath: partPath)) != nil
    }
}

/// What happens at launch to a queue that was left mid-run (quit, crash, `kill -9`).
public enum LaunchRecovery {
    /// Removes the engine's `.part` of every job that was `running` when the file was written. Returns the paths
    /// removed. Nothing else is touched: a final file, another extension or a `.part` of a job that was only
    /// waiting stays where it is.
    @discardableResult
    public static func removeInterruptedParts(_ restored: [RestoredJob], fileManager: FileManager = .default) -> [String] {
        var removed: [String] = []
        for r in restored {
            guard let out = r.interruptedOutput else { continue }
            let part = StaleOutput.partPath(forOutput: out)
            if StaleOutput.removePart(forOutput: out, fileManager: fileManager) { removed.append(part) }
        }
        return removed
    }

    /// Restore + clean-up in one step, as the app does at launch. The queue never starts by itself: restored
    /// jobs are `waiting` (or `failed` when their source is gone), never `running`.
    public static func recover(_ snapshot: QueueSnapshot, sourceExists: (String) -> Bool,
                               fileManager: FileManager = .default) -> (jobs: [RestoredJob], removedParts: [String]) {
        let jobs = QueueRestore.restore(snapshot, sourceExists: sourceExists)
        return (jobs, removeInterruptedParts(jobs, fileManager: fileManager))
    }
}

/// When the queue file is written after a job changes state.
public enum SaveTiming: Equatable, Sendable {
    case immediate, debounced

    /// A job that reached `.done` has a published output file: the file must say so before anything else can
    /// happen, otherwise a kill in the debounce window restores the job as waiting and encodes it again beside
    /// the good file. Every other transition may wait for the debounce.
    public static func afterTransition(to state: JobState) -> SaveTiming {
        state == .done ? .immediate : .debounced
    }
}

/// `queue.json` / `presets.json`: pretty JSON, written atomically (temp file + replace).
public struct JSONFileStore<Value: Codable & Sendable>: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    public static func encode(_ v: Value) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return try e.encode(v)
    }
    public static func decode(_ d: Data) throws -> Value {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(Value.self, from: d)
    }

    public func save(_ v: Value) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encode(v).write(to: url, options: .atomic)
    }

    /// nil when there is no file. An unreadable file is moved aside (`<name>.corrupt`) and reported as nil,
    /// so a bad file is never silently overwritten.
    public func load() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let v = try? Self.decode(data) { return v }
        let aside = url.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        return nil
    }
}

/// At most one write per `minInterval` (default 1 s).
public struct WriteGate: Sendable {
    public var minInterval: TimeInterval
    public private(set) var lastWrite: Date?
    public init(minInterval: TimeInterval = 1) { self.minInterval = minInterval }

    /// Seconds to wait before the next write is allowed (0 = now).
    public func delay(now: Date) -> TimeInterval {
        guard let last = lastWrite else { return 0 }
        return max(0, minInterval - now.timeIntervalSince(last))
    }
    public mutating func didWrite(at now: Date) { lastWrite = now }
}

public enum StoreLocation {
    /// `--store-dir <path>` (debug aid) wins; otherwise `<Application Support>/<bundle id>`.
    public static func resolve(arguments: [String], bundleID: String?, applicationSupport: URL) -> URL {
        if let i = arguments.firstIndex(of: "--store-dir"), arguments.indices.contains(i + 1) {
            return URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        }
        return applicationSupport.appendingPathComponent(bundleID ?? "com.exalandru.qme", isDirectory: true)
    }
}

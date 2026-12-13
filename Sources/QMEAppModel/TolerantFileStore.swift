import Foundation

/// One entry of a stored list that this build could not decode. Its JSON is kept as it was and written back at the same
/// position, so a newer or hand-edited entry survives a save by this version.
public struct SkippedEntry: Equatable, Sendable {
    /// Position in the original array.
    public let index: Int
    public let json: Data
}

public enum StoreStatus: Equatable, Sendable {
    /// No file (or it could not be read at all): start empty.
    case missing
    /// Readable. Some entries may have been skipped (`skipped`).
    case ok
    /// The file declares a higher format version than this build knows. It is never moved, renamed or rewritten.
    case newerVersion(Int)
    /// Not a JSON document of the expected shape: moved aside to `<name>.corrupt` (the previous `.corrupt` is replaced).
    case damaged
}

public enum StoreSubject: Sendable {
    case queue, presets

    var newerText: String {
        switch self {
        case .queue: "The saved queue was written by a newer version of Quantum Media Encoder. Update the app to see it."
        case .presets: "The saved presets were written by a newer version of Quantum Media Encoder. Update the app to see them."
        }
    }
    var damagedText: String {
        switch self {
        case .queue: "The saved queue could not be read. The file was set aside as queue.json.corrupt and the queue starts empty."
        case .presets: "The saved presets could not be read. The file was set aside as presets.json.corrupt and only the built-in presets are shown."
        }
    }
    func skippedText(_ n: Int) -> String {
        switch self {
        case .queue: n == 1 ? "1 saved job could not be read." : "\(n) saved jobs could not be read."
        case .presets: n == 1 ? "1 saved preset could not be read." : "\(n) saved presets could not be read."
        }
    }
}

/// `queue.json` / `presets.json` as a list of independently decoded entries inside a small envelope
/// (`{"version": N, "<arrayKey>": [ ... ]}`; presets carry no version today, so `version` is nil for them).
///
/// - A file with a higher version than `version` is never touched: the store loads nothing, and `save` does nothing.
/// - An entry that does not decode is skipped, counted, and written back verbatim at its position.
/// - A file that is not JSON of this shape is moved aside, as before.
public final class TolerantFileStore<Item: Codable> {
    public let url: URL
    public let arrayKey: String
    public let version: Int?
    public let subject: StoreSubject
    public private(set) var status: StoreStatus = .missing
    public private(set) var skipped: [SkippedEntry] = []

    public init(url: URL, arrayKey: String, version: Int?, subject: StoreSubject) {
        self.url = url; self.arrayKey = arrayKey; self.version = version; self.subject = subject
    }

    /// The one line to show where the list shows its empty state (nil = nothing to say).
    public var notice: String? {
        switch status {
        case .newerVersion: return subject.newerText
        case .damaged: return subject.damagedText
        case .ok: return skipped.isEmpty ? nil : subject.skippedText(skipped.count)
        case .missing: return nil
        }
    }

    private static func decodeItem(_ data: Data) -> Item? {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Item.self, from: data)
    }

    /// Reads the file. Entries that decode come back in order; the others are remembered for `save`.
    public func load() -> [Item] {
        skipped = []
        guard let data = try? Data(contentsOf: url) else { status = .missing; return [] }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = root[arrayKey] as? [Any] else {
            status = .damaged
            let aside = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: url, to: aside)
            return []
        }
        if let known = version, let found = root["version"] as? Int, found > known {
            status = .newerVersion(found)
            return []
        }
        var items: [Item] = []
        for (i, entry) in entries.enumerated() {
            if JSONSerialization.isValidJSONObject(entry),
               let raw = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]),
               let item = Self.decodeItem(raw) {
                items.append(item)
            } else if let raw = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .fragmentsAllowed]) {
                skipped.append(SkippedEntry(index: i, json: raw))
            }
        }
        status = .ok
        return items
    }

    /// Writes `items` (atomically) with the skipped entries put back at their original positions.
    /// Does nothing when the file on disk was written by a newer version.
    public func save(_ items: [Item]) throws {
        if case .newerVersion = status { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        var objects: [Any] = try items.map { try JSONSerialization.jsonObject(with: enc.encode($0), options: [.fragmentsAllowed]) }
        for s in skipped.sorted(by: { $0.index < $1.index }) {
            guard let raw = try? JSONSerialization.jsonObject(with: s.json, options: [.fragmentsAllowed]) else { continue }
            objects.insert(raw, at: min(s.index, objects.count))
        }
        var root: [String: Any] = [arrayKey: objects]
        if let version { root["version"] = version }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }
}

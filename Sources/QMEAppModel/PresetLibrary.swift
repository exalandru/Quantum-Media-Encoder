import Foundation
import QMECore

public struct Preset: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var subtitle: String          // describes only what the engine does
    public var accentHex: UInt32
    public var settings: JobSettings
    public var isBuiltIn: Bool
    public var createdAt: Date?

    public init(id: String, name: String, subtitle: String, accentHex: UInt32, settings: JobSettings,
                isBuiltIn: Bool = false, createdAt: Date? = nil) {
        self.id = id; self.name = name; self.subtitle = subtitle; self.accentHex = accentHex
        self.settings = settings; self.isBuiltIn = isBuiltIn; self.createdAt = createdAt
    }

    public static let violet: UInt32 = 0xa78bfa
    public static let blue: UInt32 = 0x5eb8ff

    public static let builtIn: [Preset] = [
        Preset(id: "prores422hq", name: "ProRes 422 HQ — Master", subtitle: "MOV · 10-bit 4:2:2 · source size",
               accentHex: violet, settings: JobSettings(codec: .proRes422HQ, container: .mov), isBuiltIn: true),
        Preset(id: "prores4444", name: "ProRes 4444 — Master", subtitle: "MOV · 4:4:4 · source size",
               accentHex: violet, settings: JobSettings(codec: .proRes4444, container: .mov), isBuiltIn: true),
        Preset(id: "prores4444xq", name: "ProRes 4444 XQ — Grade Master", subtitle: "MOV · 4:4:4 XQ · source size",
               accentHex: violet, settings: JobSettings(codec: .proRes4444XQ, container: .mov), isBuiltIn: true),
        Preset(id: "hevc", name: "HEVC — Delivery", subtitle: "MP4 · 8-bit 4:2:0 · source size",
               accentHex: blue, settings: JobSettings(codec: .hevc, container: .mp4), isBuiltIn: true),
        Preset(id: "h264", name: "H.264 — Review", subtitle: "MP4 · 8-bit 4:2:0 · source size",
               accentHex: blue, settings: JobSettings(codec: .h264, container: .mp4), isBuiltIn: true),
    ]

    /// The empty state offers the first four.
    public static let emptyStateChoices: [Preset] = Array(builtIn.prefix(4))
    public static let `default` = builtIn[0]

    /// "MOV · 10-bit 4:2:2 · 1920×1080 fit": only facts of the settings.
    public static func subtitle(for s: JobSettings) -> String {
        let g = s.geometry
        let size = GeometryRules.label(g, sourceWidth: nil, sourceHeight: nil)
        var text = "\(s.container.label) · \(s.codec.streamFact) · \(size)"
        if let b = RateFields.fixedBitrateTag(s) { text += " · " + b }
        if let k = RateFields.fixedKeyframeTag(s) { text += " · " + k }
        return text
    }
}

/// Built-in presets (read-only) + the user's own. Pure value type; persistence is `JSONFileStore`.
public struct PresetLibrary: Codable, Equatable, Sendable {
    public private(set) var user: [Preset]

    public init(user: [Preset] = []) { self.user = user }

    public var all: [Preset] { Preset.builtIn + user }

    public func find(_ id: String) -> Preset? { all.first { $0.id == id } }
    public func preset(_ id: String) -> Preset { find(id) ?? .default }

    /// Name of a job's preset: the live name while it exists, else the stored name marked deleted.
    public func resolve(id: String, storedName: String) -> (name: String, deleted: Bool) {
        if let p = find(id) { return (p.name, false) }
        return (storedName, true)
    }

    /// Adds a user preset from settings. Empty names are refused (nil).
    @discardableResult
    public mutating func add(name: String, settings: JobSettings, now: Date = Date()) -> Preset? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        let p = Preset(id: "user-" + UUID().uuidString, name: n, subtitle: Preset.subtitle(for: settings),
                       accentHex: settings.codec.isProRes ? Preset.violet : Preset.blue, settings: settings,
                       isBuiltIn: false,
                       createdAt: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)))   // ISO-8601 keeps whole seconds
        user.append(p)
        return p
    }

    /// "X copy", "X copy 2", … never equal to an existing name.
    public func uniqueName(base: String) -> String {
        let names = Set(all.map(\.name))
        var candidate = base + " copy", n = 2
        while names.contains(candidate) { candidate = "\(base) copy \(n)"; n += 1 }
        return candidate
    }

    @discardableResult
    public mutating func duplicate(_ id: String, now: Date = Date()) -> Preset? {
        guard let src = find(id) else { return nil }
        return add(name: uniqueName(base: src.name), settings: src.settings, now: now)
    }

    /// Built-in presets cannot be renamed; an empty name is refused.
    @discardableResult
    public mutating func rename(_ id: String, to name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = user.firstIndex(where: { $0.id == id }) else { return false }
        user[i].name = n
        return true
    }

    /// Built-in presets cannot be deleted.
    @discardableResult
    public mutating func delete(_ id: String) -> Bool {
        guard let i = user.firstIndex(where: { $0.id == id }) else { return false }
        user.remove(at: i)
        return true
    }
}

import Foundation
import SwiftUI
import QMECore

/// What a job will actually ask the engine for. Mirrors `Recipe` minus things the UI cannot set yet.
struct JobSettings: Codable, Equatable, Sendable {
    var codec: OutputCodec
    var container: OutputContainer
    var audio: AudioMode = .passthrough
    var colorTags: ColorTags = ColorTags()

    var recipe: Recipe { Recipe(container: container, codec: codec, audio: audio, colorTags: colorTags) }
}

/// Built-in presets (no persistence yet; user presets are a later step).
struct Preset: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var subtitle: String          // describes only what the engine does
    var accentHex: UInt32
    var settings: JobSettings

    var accent: Color { Color(hex: accentHex) }

    static let builtIn: [Preset] = [
        Preset(id: "prores422hq", name: "ProRes 422 HQ — Master", subtitle: "MOV · 10-bit 4:2:2 · source size",
               accentHex: 0xa78bfa, settings: JobSettings(codec: .proRes422HQ, container: .mov)),
        Preset(id: "prores4444", name: "ProRes 4444 — Master", subtitle: "MOV · 4:4:4 · source size",
               accentHex: 0xa78bfa, settings: JobSettings(codec: .proRes4444, container: .mov)),
        Preset(id: "prores4444xq", name: "ProRes 4444 XQ — Grade Master", subtitle: "MOV · 4:4:4 XQ · source size",
               accentHex: 0xa78bfa, settings: JobSettings(codec: .proRes4444XQ, container: .mov)),
        Preset(id: "hevc", name: "HEVC — Delivery", subtitle: "MP4 · 8-bit 4:2:0 · source size",
               accentHex: 0x5eb8ff, settings: JobSettings(codec: .hevc, container: .mp4)),
        Preset(id: "h264", name: "H.264 — Review", subtitle: "MP4 · 8-bit 4:2:0 · source size",
               accentHex: 0x5eb8ff, settings: JobSettings(codec: .h264, container: .mp4)),
    ]

    /// The empty state offers the first four.
    static let emptyStateChoices: [Preset] = Array(builtIn.prefix(4))
    static let `default` = builtIn[0]
    static func find(_ id: String) -> Preset { builtIn.first { $0.id == id } ?? .default }
}

extension OutputCodec {
    /// Short name used in file names and spec pills.
    var label: String {
        switch self {
        case .proRes422HQ: "ProRes 422 HQ"
        case .proRes4444: "ProRes 4444"
        case .proRes4444XQ: "ProRes 4444 XQ"
        case .h264: "H.264"
        case .hevc: "HEVC"
        }
    }
    var isProRes: Bool { self == .proRes422HQ || self == .proRes4444 || self == .proRes4444XQ }

    /// "10-bit 4:2:2" etc. from the first (best) candidate pixel format: a fact of the codec.
    var pixelFormatFact: String {
        guard let c = candidatePixelFormats.first else { return "—" }
        let spaced = c.chroma.map(String.init).joined(separator: ":")
        return (c.bitDepth.map { "\($0)-bit " } ?? "") + spaced
    }
}

extension OutputContainer {
    var label: String { rawValue.uppercased() }
}

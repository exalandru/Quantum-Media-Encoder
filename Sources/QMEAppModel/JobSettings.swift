import Foundation
import QMECore

public enum JobState: String, Codable, Equatable, Sendable {
    case queued, probing, waiting, running, done, failed, refused
    public var isFinished: Bool { self == .done || self == .failed || self == .refused }
}

/// Size & crop as the user typed it. Empty width/height = the (cropped) source size.
public struct GeometrySettings: Codable, Equatable, Sendable {
    public var width: Int?
    public var height: Int?
    public var fit: FitMode
    public var cropLeft: Int
    public var cropRight: Int
    public var cropTop: Int
    public var cropBottom: Int

    public init(width: Int? = nil, height: Int? = nil, fit: FitMode = .fit,
                cropLeft: Int = 0, cropRight: Int = 0, cropTop: Int = 0, cropBottom: Int = 0) {
        self.width = width; self.height = height; self.fit = fit
        self.cropLeft = cropLeft; self.cropRight = cropRight; self.cropTop = cropTop; self.cropBottom = cropBottom
    }

    public var hasCrop: Bool { cropLeft != 0 || cropRight != 0 || cropTop != 0 || cropBottom != 0 }
    public var hasSize: Bool { width != nil || height != nil }
    public var isIdentity: Bool { !hasCrop && !hasSize }
}

/// What a job will actually ask the engine for. Mirrors `Recipe` minus things the UI cannot set yet.
public struct JobSettings: Codable, Equatable, Sendable {
    public var codec: OutputCodec
    public var container: OutputContainer
    public var audio: AudioMode
    public var colorTags: ColorTags
    public var geometry: GeometrySettings
    /// Constant frame rate (one of `ConformRate.supported`, by nominal value); nil = the source's own timing.
    public var conformFPS: Double?
    /// Copy the compressed video untouched (rewrap). `codec` is then ignored by the engine.
    public var copyVideo: Bool
    /// H.264 / HEVC average bitrate in Mb/s; nil = auto (the engine's `RateControl.autoBitrateMbps`).
    public var bitrateMbps: Double?
    /// H.264 / HEVC maximum key-frame interval in seconds; nil = auto.
    public var keyframeIntervalSeconds: Double?
    /// HEVC bit depth (8 or 10); nil = 8, and what every file written before HDR means.
    public var bitDepth: Int?

    public init(codec: OutputCodec, container: OutputContainer, audio: AudioMode = .passthrough,
                colorTags: ColorTags = ColorTags(), geometry: GeometrySettings = GeometrySettings(),
                conformFPS: Double? = nil, copyVideo: Bool = false,
                bitrateMbps: Double? = nil, keyframeIntervalSeconds: Double? = nil, bitDepth: Int? = nil) {
        self.bitDepth = bitDepth
        self.codec = codec; self.container = container; self.audio = audio
        self.colorTags = colorTags; self.geometry = geometry
        self.conformFPS = conformFPS; self.copyVideo = copyVideo
        self.bitrateMbps = bitrateMbps; self.keyframeIntervalSeconds = keyframeIntervalSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case codec, container, audio, colorTags, geometry, conformFPS, copyVideo, bitrateMbps, keyframeIntervalSeconds, bitDepth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        codec = try c.decode(OutputCodec.self, forKey: .codec)
        container = try c.decode(OutputContainer.self, forKey: .container)
        audio = try c.decodeIfPresent(AudioMode.self, forKey: .audio) ?? .passthrough
        colorTags = try c.decodeIfPresent(ColorTags.self, forKey: .colorTags) ?? ColorTags()
        geometry = try c.decodeIfPresent(GeometrySettings.self, forKey: .geometry) ?? GeometrySettings()
        conformFPS = try c.decodeIfPresent(Double.self, forKey: .conformFPS)
        copyVideo = try c.decodeIfPresent(Bool.self, forKey: .copyVideo) ?? false
        bitrateMbps = try c.decodeIfPresent(Double.self, forKey: .bitrateMbps)
        keyframeIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .keyframeIntervalSeconds)
        bitDepth = try c.decodeIfPresent(Int.self, forKey: .bitDepth)
    }

    /// Rate control applies to H.264 / HEVC re-encodes only (ProRes has a fixed data rate, a copy has none).
    public var hasRateControl: Bool { !copyVideo && !codec.isProRes }

    /// The engine recipe. The source size is needed to fill an empty width/height; without it
    /// (not probed yet) a half-empty size cannot be resolved and no size is sent.
    ///
    /// `trim` is per job (never part of the settings or of a preset); nil or the whole file = no trim.
    /// With Copy video the engine refuses crop, size, colour tags and conform, so none of them is sent
    /// (the inspector locks them; `JobValidation` reports a stored combination before the queue runs it).
    public func recipe(sourceWidth: Int?, sourceHeight: Int?, trim: TrimRange? = nil,
                       sourceDuration: Double? = nil) -> Recipe {
        let cut = trim.flatMap { t -> Trim? in
            if let d = sourceDuration, t.isWhole(duration: d) { return nil }
            return Trim(startSeconds: t.start, durationSeconds: t.end - t.start)
        }
        if copyVideo {
            return Recipe(container: container, codec: codec, audio: audio, trim: cut, copyVideo: true)
        }
        let g = geometry
        let crop = g.hasCrop ? Crop(left: g.cropLeft, right: g.cropRight, top: g.cropTop, bottom: g.cropBottom) : nil
        var size: OutputSize?
        if g.hasSize {
            let cw = sourceWidth.map { $0 - g.cropLeft - g.cropRight }
            let ch = sourceHeight.map { $0 - g.cropTop - g.cropBottom }
            if let w = g.width ?? cw, let h = g.height ?? ch { size = OutputSize(width: w, height: h) }
        }
        return Recipe(container: container, codec: codec, audio: audio, colorTags: colorTags,
                      conformFPS: conformFPS, crop: crop, size: size, fit: g.fit, trim: cut,
                      bitrateMbps: bitrateMbps, keyframeIntervalSeconds: keyframeIntervalSeconds, bitDepth: bitDepth)
    }
}

// MARK: - Codec facts shown in the UI

extension OutputCodec {
    /// Short name used in file names and spec pills.
    public var label: String {
        switch self {
        case .proRes422HQ: "ProRes 422 HQ"
        case .proRes4444: "ProRes 4444"
        case .proRes4444XQ: "ProRes 4444 XQ"
        case .h264: "H.264"
        case .hevc: "HEVC"
        }
    }

    /// "10-bit 4:2:2" etc. from the first (best) candidate pixel format: a fact of the codec.
    public var pixelFormatFact: String {
        guard let c = candidatePixelFormats.first else { return "—" }
        let spaced = c.chroma.map(String.init).joined(separator: ":")
        return (c.bitDepth.map { "\($0)-bit " } ?? "") + spaced
    }

    /// What the written stream carries (shown on presets, output cards and spec pills). ProRes 4444/XQ
    /// streams are 12-bit by profile whatever the encoder input (measured with ffprobe: yuv(a)444p12le).
    public var streamFact: String {
        switch self {
        case .h264, .hevc: return "8-bit 4:2:0"
        case .proRes422HQ: return "10-bit 4:2:2"
        case .proRes4444, .proRes4444XQ: return "12-bit 4:4:4"
        }
    }

    /// Chroma family of the encoder input ("420", "422", "444") the geometry rules depend on.
    public var chroma: String { candidatePixelFormats.first?.chroma ?? "420" }
}

extension OutputContainer {
    public var label: String { rawValue.uppercased() }
}

// MARK: - Geometry rules (mirror of the engine's ChainGeometry.resolve)

public enum GeometryRules {
    public static let maxEdge = 8192

    /// The reason the engine would refuse this geometry, or nil. Same checks, same order as
    /// `ChainGeometry.resolve`; the engine stays the authority.
    public static func validate(_ g: GeometrySettings, sourceWidth: Int, sourceHeight: Int, chroma: String) -> String? {
        guard g.cropLeft >= 0, g.cropRight >= 0, g.cropTop >= 0, g.cropBottom >= 0 else {
            return "Crop values must be 0 or more."
        }
        let cw = sourceWidth - g.cropLeft - g.cropRight
        let ch = sourceHeight - g.cropTop - g.cropBottom
        guard cw >= 2, ch >= 2 else {
            return "This crop leaves \(cw)×\(ch) of \(sourceWidth)×\(sourceHeight); at least 2×2 must remain."
        }
        let w = g.width ?? cw, h = g.height ?? ch
        guard w >= 2, h >= 2 else { return "Output size \(w)×\(h) is below 2×2." }
        guard w <= maxEdge, h <= maxEdge else { return "Output size \(w)×\(h) exceeds \(maxEdge)×\(maxEdge)." }
        if chroma != "444", w % 2 != 0 {
            return "Output width \(w) must be even for 4:\(chroma == "420" ? "2:0" : "2:2") output."
        }
        if chroma == "420", h % 2 != 0 { return "Output height \(h) must be even for 4:2:0 output." }
        return nil
    }

    /// Resulting frame size, nil while the source size is unknown.
    public static func outputSize(_ g: GeometrySettings, sourceWidth: Int?, sourceHeight: Int?) -> (width: Int, height: Int)? {
        guard let sw = sourceWidth, let sh = sourceHeight else {
            if let w = g.width, let h = g.height, !g.hasCrop { return (w, h) }
            return nil
        }
        let cw = sw - g.cropLeft - g.cropRight, ch = sh - g.cropTop - g.cropBottom
        return (g.width ?? cw, g.height ?? ch)
    }

    /// "source size", "1920×1080 fit", "1900×1060 crop".
    public static func label(_ g: GeometrySettings, sourceWidth: Int?, sourceHeight: Int?) -> String {
        if g.isIdentity { return "source size" }
        guard let s = outputSize(g, sourceWidth: sourceWidth, sourceHeight: sourceHeight) else {
            return g.hasCrop ? "cropped" : "custom size"
        }
        return "\(s.width)×\(s.height) " + (g.hasSize ? g.fit.rawValue : "crop")
    }
}

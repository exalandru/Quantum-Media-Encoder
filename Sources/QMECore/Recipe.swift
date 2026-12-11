import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// Explicit color tags. `nil` means "keep the source's value", resolved per
/// field. `range` ("video"/"full") is not free: it is dictated by the encoder
/// pixel format; a different request is refused, never ignored.
public struct ColorTags: Codable, Sendable, Equatable {
    public var primaries: String?
    public var transfer: String?
    public var matrix: String?
    public var range: String?

    public init(primaries: String? = nil, transfer: String? = nil, matrix: String? = nil, range: String? = nil) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
    }

    /// True when any field is set.
    public var hasAny: Bool {
        primaries != nil || transfer != nil || matrix != nil || range != nil
    }
}

public enum OutputContainer: String, Codable, Sendable, CaseIterable {
    case mov
    case mp4

    public var fileType: AVFileType { self == .mp4 ? .mp4 : .mov }

    /// Container strings that AVFoundation opens cleanly for write. Anything
    /// else is refused rather than guessed at.
    public static func from(_ container: String) -> OutputContainer? {
        switch container.lowercased() {
        case "mov", "qt", "quicktime", "m4v": return .mov
        case "mp4": return .mp4
        default: return nil
        }
    }
}

public enum OutputCodec: String, Codable, Sendable, CaseIterable {
    case proRes422HQ
    case proRes4444
    case proRes4444XQ
    case h264
    case hevc

    public var cmType: CMVideoCodecType {
        switch self {
        case .proRes422HQ: return kCMVideoCodecType_AppleProRes422HQ
        case .proRes4444: return kCMVideoCodecType_AppleProRes4444
        case .proRes4444XQ: return kCMVideoCodecType_AppleProRes4444XQ
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        }
    }

    /// The fourcc string the writer expects (not the OSType).
    public var fourcc: String {
        switch self {
        case .proRes422HQ: return "apch"
        case .proRes4444: return "ap4h"
        case .proRes4444XQ: return "ap4x"
        case .h264: return "avc1"
        case .hevc: return "hvc1"
        }
    }

    public var isProRes: Bool { self == .proRes422HQ || self == .proRes4444 || self == .proRes4444XQ }

    /// Containers this codec may be written into. ProRes is QuickTime-only;
    /// the writer's own `canAdd` is the final authority and is still consulted.
    public func isAllowed(in container: OutputContainer) -> Bool {
        switch self {
        case .proRes422HQ, .proRes4444, .proRes4444XQ: return container == .mov
        case .h264, .hevc: return true
        }
    }

    /// Encoder input pixel formats allowed by the approved pixel-format
    /// contract (ARCHITECTURE "Pixel-format matrix"), best first. The E1
    /// capability probe walks this list on the machine where the encode runs;
    /// nothing outside this list is ever tried (no silent format fallback).
    ///   - H.264 / HEVC: 8-bit 4:2:0, video range.
    ///   - ProRes 422 HQ: 4:2:2 10-bit.
    ///   - ProRes 4444 / XQ: the 4:4:4 family (10-bit bi-planar, then 16-bit).
    public var candidatePixelFormats: [PixelFormatCandidate] {
        switch self {
        case .h264, .hevc:
            return [
                PixelFormatCandidate(osType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     label: "420v", chroma: "420", bitDepth: 8, range: "video"),
            ]
        case .proRes422HQ:
            return [
                PixelFormatCandidate(osType: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                                     label: "x422", chroma: "422", bitDepth: 10, range: "video"),
                PixelFormatCandidate(osType: kCVPixelFormatType_422YpCbCr10,
                                     label: "v210", chroma: "422", bitDepth: 10, range: "video"),
            ]
        case .proRes4444, .proRes4444XQ:
            return [
                PixelFormatCandidate(osType: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                                     label: "x444", chroma: "444", bitDepth: 10, range: "video"),
                PixelFormatCandidate(osType: kCVPixelFormatType_4444AYpCbCr16,
                                     label: "y416", chroma: "444", bitDepth: 16, range: "video"),
            ]
        }
    }
}

extension OutputCodec {
    /// The candidates for a bit depth: HEVC at 10 bit takes the 10-bit 4:2:0 bi-planar format (HEVC Main10); every
    /// other combination is `candidatePixelFormats`.
    public func candidatePixelFormats(bitDepth: Int?) -> [PixelFormatCandidate] {
        guard self == .hevc, bitDepth == 10 else { return candidatePixelFormats }
        return [PixelFormatCandidate(osType: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                     label: "x420", chroma: "420", bitDepth: 10, range: "video")]
    }
}

/// One encoder-input pixel format and the facts the output must show for the
/// probe (and every conversion) to accept it.
public struct PixelFormatCandidate: Sendable, Equatable {
    public let osType: OSType
    public let label: String
    /// "420", "422" or "444".
    public let chroma: String
    /// Sample bit depth of the stream. nil = not expressible in the stream
    /// description (ProRes: fixed by the profile).
    public let bitDepth: Int?
    /// "video" (limited) or "full". Written into the output and verified.
    public let range: String
}

public enum AudioMode: Codable, Sendable, Hashable {
    /// Copy every audio track through untouched. Refused (typed error) if the
    /// target container cannot hold the source audio as-is.
    case passthrough
    /// Drop audio deliberately. A declared choice, never a fallback.
    case none
    /// Decode every source audio track and re-encode it as AAC-LC. `bitrate` is
    /// bits per second PER STEREO PAIR (the UI offers 128/192/256/320 kbps); the
    /// encoder bitrate of a track is `bitrate * channels / 2` (mono 64 k at 128 k,
    /// 5.1 = 3 pairs = 384 k). Channel count and layout are preserved up to 8
    /// channels; the sample rate is kept for 44.1/48 kHz, else resampled to 48 kHz.
    case aac(bitrate: Int)

    /// Stable text form, also the Codable form ("passthrough", "none", "aac:192000").
    /// Older recipes only ever contained the first two, so they still decode.
    public var rawValue: String {
        switch self {
        case .passthrough: return "passthrough"
        case .none: return "none"
        case .aac(let bitrate): return "aac:\(bitrate)"
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "passthrough": self = .passthrough
        case "none": self = .none
        default:
            guard rawValue.hasPrefix("aac:"), let bitrate = Int(rawValue.dropFirst(4)), bitrate > 0 else { return nil }
            self = .aac(bitrate: bitrate)
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let mode = AudioMode(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "unknown audio mode \(raw)"))
        }
        self = mode
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A frame-accurate cut on the source's video timeline. `start` is measured from
/// the first presented video frame of the source (`ProbeReport.videoStart`),
/// both are exact rational times. The output keeps the frames whose
/// presentation time lies in the half-open range [start, start + duration) and
/// is rebased so that the range start is output time 0 (source frame spacing
/// preserved exactly). A range running past the end of the video is clamped to it.
public struct Trim: Codable, Sendable, Equatable {
    public var start: CMTime
    public var duration: CMTime

    public init(start: CMTime, duration: CMTime) {
        self.start = start
        self.duration = duration
    }

    /// Seconds → rational time with a 1/60000 s grid (exact for every value the UI
    /// or qmebench can type with up to four decimals).
    public init(startSeconds: Double, durationSeconds: Double) {
        self.start = CMTime(value: CMTimeValue((startSeconds * 60_000).rounded()), timescale: 60_000)
        self.duration = CMTime(value: CMTimeValue((durationSeconds * 60_000).rounded()), timescale: 60_000)
    }

    private enum CodingKeys: String, CodingKey { case startValue, startTimescale, durationValue, durationTimescale }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = CMTime(value: try c.decode(Int64.self, forKey: .startValue),
                       timescale: try c.decode(Int32.self, forKey: .startTimescale))
        duration = CMTime(value: try c.decode(Int64.self, forKey: .durationValue),
                          timescale: try c.decode(Int32.self, forKey: .durationTimescale))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(start.value, forKey: .startValue)
        try c.encode(start.timescale, forKey: .startTimescale)
        try c.encode(duration.value, forKey: .durationValue)
        try c.encode(duration.timescale, forKey: .durationTimescale)
    }

    public static func == (a: Trim, b: Trim) -> Bool {
        CMTimeCompare(a.start, b.start) == 0 && CMTimeCompare(a.duration, b.duration) == 0
    }
}

/// One immutable description of "convert this source into this format".
/// The CLI and the GUI both build this; the engine never sees anything else.
public struct Recipe: Codable, Sendable, Equatable {
    public var container: OutputContainer
    public var codec: OutputCodec
    public var audio: AudioMode
    public var colorTags: ColorTags
    /// VFR→CFR conformance target: one of 23.976, 24, 25, 29.97, 30, 50, 59.94,
    /// 60 (resolved to the exact rational, e.g. 30000/1001); any other value is
    /// refused with `PipelineError.conformUnsupported`, never rounded.
    /// Nil = preserve source timing.
    public var conformFPS: Double?
    /// Frame-accurate cut (see `Trim`). Nil = the whole source.
    public var trim: Trim?
    /// Copy the compressed video untouched (MOV↔MP4 rewrap, no re-encode).
    /// `codec` is ignored when set. Deliberately a flag and not an `OutputCodec`
    /// case: `OutputCodec` is switched over exhaustively by the app model, which
    /// this phase must not change. Refused (typed) together with colour tags,
    /// crop, size, matrix or conform.
    public var copyVideo: Bool
    /// Pixels removed from each edge of the STORED source frame (before any
    /// display rotation). Nil or all zero = no crop.
    public var crop: Crop?
    /// Output frame size. Nil = the cropped size (no resize).
    public var size: OutputSize?
    /// How the cropped source is placed into `size`. Meaningless without `size`.
    public var fit: FitMode
    /// H.264 / HEVC average bitrate in Mb/s (0.5…800). Nil = auto (`RateControl.autoBitrateMbps`).
    /// Refused (typed) for ProRes and `copyVideo`: they have no rate control.
    public var bitrateMbps: Double?
    /// H.264 / HEVC maximum key-frame interval in seconds (0.1…60). Nil = auto = 2 s. Same refusal as the bitrate.
    public var keyframeIntervalSeconds: Double?
    /// HEVC sample bit depth: 8 or 10. Nil = 8 (every recipe written before HDR). Refused (typed) for every other codec.
    public var bitDepth: Int?

    public init(container: OutputContainer, codec: OutputCodec, audio: AudioMode = .passthrough,
                colorTags: ColorTags = ColorTags(), conformFPS: Double? = nil,
                crop: Crop? = nil, size: OutputSize? = nil, fit: FitMode = .fit,
                trim: Trim? = nil, copyVideo: Bool = false,
                bitrateMbps: Double? = nil, keyframeIntervalSeconds: Double? = nil, bitDepth: Int? = nil) {
        self.bitDepth = bitDepth
        self.bitrateMbps = bitrateMbps
        self.keyframeIntervalSeconds = keyframeIntervalSeconds
        self.container = container
        self.codec = codec
        self.audio = audio
        self.colorTags = colorTags
        self.conformFPS = conformFPS
        self.crop = crop
        self.size = size
        self.fit = fit
        self.trim = trim
        self.copyVideo = copyVideo
    }

    private enum CodingKeys: String, CodingKey {
        case container, codec, audio, colorTags, conformFPS, crop, size, fit, trim, copyVideo, bitrateMbps, keyframeIntervalSeconds, bitDepth
    }

    /// Older recipes have no geometry, trim, copy or rate-control keys: they decode as identity / auto.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        container = try c.decode(OutputContainer.self, forKey: .container)
        codec = try c.decode(OutputCodec.self, forKey: .codec)
        audio = try c.decode(AudioMode.self, forKey: .audio)
        colorTags = try c.decode(ColorTags.self, forKey: .colorTags)
        conformFPS = try c.decodeIfPresent(Double.self, forKey: .conformFPS)
        crop = try c.decodeIfPresent(Crop.self, forKey: .crop)
        size = try c.decodeIfPresent(OutputSize.self, forKey: .size)
        fit = try c.decodeIfPresent(FitMode.self, forKey: .fit) ?? .fit
        trim = try c.decodeIfPresent(Trim.self, forKey: .trim)
        copyVideo = try c.decodeIfPresent(Bool.self, forKey: .copyVideo) ?? false
        bitrateMbps = try c.decodeIfPresent(Double.self, forKey: .bitrateMbps)
        keyframeIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .keyframeIntervalSeconds)
        bitDepth = try c.decodeIfPresent(Int.self, forKey: .bitDepth)
    }
}

/// Source pixels removed from each edge (all >= 0).
public struct Crop: Codable, Sendable, Equatable {
    public var left: Int
    public var right: Int
    public var top: Int
    public var bottom: Int

    public init(left: Int, right: Int, top: Int, bottom: Int) {
        self.left = left; self.right = right; self.top = top; self.bottom = bottom
    }

    public var isZero: Bool { left == 0 && right == 0 && top == 0 && bottom == 0 }
}

public struct OutputSize: Codable, Sendable, Equatable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width; self.height = height
    }
}

public enum FitMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Whole cropped image inside the frame; bars of video-range black.
    case fit
    /// Frame completely covered; the cropped image is centre-cropped to the aspect.
    case fill
    /// Both axes scaled independently (aspect ratio not kept).
    case stretch
}

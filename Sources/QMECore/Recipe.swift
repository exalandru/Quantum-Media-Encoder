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

public enum AudioMode: String, Codable, Sendable, Equatable {
    /// Copy every audio track through untouched. Refused (typed error) if the
    /// target container cannot hold the source audio as-is.
    case passthrough
    /// Drop audio deliberately. A declared choice, never a fallback.
    case none
}

/// One immutable description of "convert this source into this format".
/// The CLI and the GUI both build this; the engine never sees anything else.
public struct Recipe: Codable, Sendable, Equatable {
    public var container: OutputContainer
    public var codec: OutputCodec
    public var audio: AudioMode
    public var colorTags: ColorTags
    /// VFR→CFR conformance target. Not implemented yet (E3): a non-nil value is
    /// refused with `PipelineError.conformUnsupported`, never ignored.
    /// Nil = preserve source timing.
    public var conformFPS: Double?

    public init(container: OutputContainer, codec: OutputCodec, audio: AudioMode = .passthrough,
                colorTags: ColorTags = ColorTags(), conformFPS: Double? = nil) {
        self.container = container
        self.codec = codec
        self.audio = audio
        self.colorTags = colorTags
        self.conformFPS = conformFPS
    }
}

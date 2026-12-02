import Foundation

/// Rate control of the H.264 / HEVC encoders: pure functions, so the app can display exactly the number
/// the engine writes.
public enum RateControl {
    /// Average bitrate limits a recipe may ask for (Mb/s) and the key-frame interval limits (s).
    public static let bitrateRangeMbps: ClosedRange<Double> = 0.5...800
    public static let keyframeRangeSeconds: ClosedRange<Double> = 0.1...60
    /// Key-frame interval when the recipe leaves it open.
    public static let autoKeyframeSeconds = 2.0

    /// Bits per pixel per frame the auto bitrate aims for.
    public static func bitsPerPixelPerFrame(_ codec: OutputCodec) -> Double? {
        switch codec {
        case .h264: return 0.20
        case .hevc: return 0.10
        case .proRes422HQ, .proRes4444, .proRes4444XQ: return nil
        }
    }

    /// Auto average bitrate in Mb/s for the OUTPUT size and frame rate: bits-per-pixel × pixels × fps, rounded
    /// to the nearest 0.5 Mb/s, at least 1 Mb/s (H.264 1920×1080 at 25 fps → 10.5). Nil for ProRes (no rate control).
    public static func autoBitrateMbps(codec: OutputCodec, width: Int, height: Int, fps: Double) -> Double? {
        guard let bpp = bitsPerPixelPerFrame(codec), width > 0, height > 0, fps.isFinite, fps > 0 else { return nil }
        let mbps = bpp * Double(width) * Double(height) * fps / 1_000_000
        return max((mbps * 2).rounded() / 2, 1)
    }

    /// Max key-frame distance in frames for an interval in seconds at `fps` (at least 1).
    public static func keyframeFrames(seconds: Double, fps: Double) -> Int {
        max(Int((seconds * fps).rounded()), 1)
    }

    /// What will be written for this recipe, size and rate.
    public struct Resolved: Sendable, Equatable {
        public var bitrateMbps: Double
        public var keyframeSeconds: Double
        public var keyframeFrames: Int
        /// True when the bitrate was not asked for (the auto value).
        public var bitrateIsAuto: Bool
        public var keyframeIsAuto: Bool
    }

    /// Refuses (typed, before any file exists) a value out of range, and any value for a codec without rate
    /// control (ProRes, video copy).
    public static func validate(_ recipe: Recipe) throws {
        if let b = recipe.bitrateMbps {
            guard b.isFinite, bitrateRangeMbps.contains(b) else { throw PipelineError.bitrateOutOfRange(b) }
        }
        if let k = recipe.keyframeIntervalSeconds {
            guard k.isFinite, keyframeRangeSeconds.contains(k) else { throw PipelineError.keyframeIntervalOutOfRange(k) }
        }
        guard recipe.bitrateMbps != nil || recipe.keyframeIntervalSeconds != nil else { return }
        if recipe.copyVideo { throw PipelineError.rateControlUnsupported(codec: "Video copy") }
        if bitsPerPixelPerFrame(recipe.codec) == nil { throw PipelineError.rateControlUnsupported(codec: recipe.codec.displayName) }
    }

    /// Resolves the auto values for the output size and rate. Nil = nothing to write (ProRes, video copy).
    public static func resolve(recipe: Recipe, width: Int, height: Int, fps: Double) throws -> Resolved? {
        try validate(recipe)
        guard !recipe.copyVideo, bitsPerPixelPerFrame(recipe.codec) != nil else { return nil }
        let auto = autoBitrateMbps(codec: recipe.codec, width: width, height: height, fps: fps) ?? 1
        let seconds = recipe.keyframeIntervalSeconds ?? autoKeyframeSeconds
        return Resolved(bitrateMbps: recipe.bitrateMbps ?? auto, keyframeSeconds: seconds,
                        keyframeFrames: keyframeFrames(seconds: seconds, fps: fps),
                        bitrateIsAuto: recipe.bitrateMbps == nil, keyframeIsAuto: recipe.keyframeIntervalSeconds == nil)
    }
}

extension OutputCodec {
    /// Human name for messages.
    public var displayName: String {
        switch self {
        case .proRes422HQ: return "ProRes 422 HQ"
        case .proRes4444: return "ProRes 4444"
        case .proRes4444XQ: return "ProRes 4444 XQ"
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }
}

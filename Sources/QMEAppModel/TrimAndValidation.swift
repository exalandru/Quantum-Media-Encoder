import Foundation
import QMECore

// MARK: - Trim

/// A job's cut, in seconds from the first presented video frame (the engine's `Trim` origin).
/// Lives on the JOB, never in `JobSettings` / presets.
public struct TrimRange: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public init(start: Double, end: Double) { self.start = start; self.end = end }

    public var duration: Double { end - start }

    /// True when the range covers the whole source (start at 0, end at or past the duration).
    public func isWhole(duration d: Double) -> Bool { start <= 0.0005 && end >= d - 0.0005 }
}

/// Frame grid rule: In / Out are snapped to multiples of 1 / fps, where fps is the source's NOMINAL
/// frame rate (`ProbeReport.fps`; 30 when unknown). A variable-rate source has no exact grid, so the
/// frame count of a VFR source is an estimate (the card reports the real count once encoded).
/// Out is clamped to the duration (a whole-file Out is the exact duration, not a grid point).
public enum FrameGrid {
    public static let fallbackFPS = 30.0

    /// The grid used for a probed nominal rate. Probes report the track's average rate (29.9968 for a
    /// "30 fps" iPhone clip), which would put In / Out on 6.5003 s instead of 6.500 s; a rate within 0.5 % of
    /// one of the standard rates (23.976 … 60, exact rationals such as 30000/1001) uses that standard rate.
    public static func gridRate(_ fps: Double?) -> Double {
        guard let fps, fps.isFinite, fps > 0 else { return fallbackFPS }
        let standard: [Double] = [24_000.0 / 1001, 24, 25, 30_000.0 / 1001, 30, 50, 60_000.0 / 1001, 60]
        if let near = standard.min(by: { abs($0 - fps) < abs($1 - fps) }), abs(near - fps) / near < 0.005 { return near }
        return fps
    }

    public static func snap(_ t: Double, fps: Double?, duration: Double) -> Double {
        let f = gridRate(fps)
        // Within half a frame of the end (and not past it) is the end: a whole-file Out is the exact duration.
        if t <= duration + 0.0005, abs(t - duration) <= 0.5 / f { return duration }
        let snapped = (t * f).rounded() / f
        return min(max(snapped, 0), duration)
    }

    /// A time TYPED into a field: snapped to the grid, but a value past the end is kept (past the end) so the
    /// inspector can show the invalid state instead of silently correcting it. A value at or before the end
    /// that rounds up beyond it lands on the duration.
    public static func snapTyped(_ t: Double, fps: Double?, duration: Double) -> Double {
        if t > duration + 0.0005 {
            let f = gridRate(fps)
            return (t * f).rounded() / f
        }
        return snap(t, fps: fps, duration: duration)
    }

    /// Frames in [start, end): the duration times the grid rate, rounded.
    public static func frameCount(start: Double, end: Double, fps: Double?) -> Int {
        max(0, Int(((end - start) * gridRate(fps)).rounded()))
    }

    /// `mm:ss.mmm` (`h:mm:ss.mmm` from one hour).
    public static func format(_ seconds: Double) -> String {
        let ms = Int((max(seconds, 0) * 1000).rounded())
        let h = ms / 3_600_000, m = (ms / 60_000) % 60, s = (ms / 1000) % 60, milli = ms % 1000
        return h > 0 ? String(format: "%d:%02d:%02d.%03d", h, m, s, milli) : String(format: "%02d:%02d.%03d", m, s, milli)
    }

    /// Parses `ss`, `ss.mmm`, `mm:ss.mmm`, `h:mm:ss.mmm` (a comma works as the decimal mark). nil when malformed.
    public static func parse(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !t.isEmpty else { return nil }
        let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 3 else { return nil }
        var total = 0.0
        for (i, p) in parts.enumerated() {
            guard let v = Double(p), v >= 0, v.isFinite, !p.contains("e"), !p.contains("E") else { return nil }
            // Only the last component may carry a fraction.
            if i < parts.count - 1, p.contains(".") { return nil }
            total = total * 60 + v
        }
        return total
    }
}

// MARK: - Validation

/// What the validator needs to know about the source.
public struct SourceFacts: Equatable, Sendable {
    public var duration: Double
    public var fps: Double?
    public var isVFR: Bool
    public var audioChannels: Int?
    /// FourCC of the first audio track as probed ("aac ", "lpcm", "sowt"…); nil = no audio.
    public var audioFormat: String?

    public init(duration: Double, fps: Double?, isVFR: Bool = false, audioChannels: Int? = nil, audioFormat: String? = nil) {
        self.duration = duration; self.fps = fps; self.isVFR = isVFR
        self.audioChannels = audioChannels; self.audioFormat = audioFormat
    }

    public init(_ r: ProbeReport) {
        self.init(duration: r.duration, fps: r.fps, isVFR: r.isVFR, audioChannels: r.audioChannels, audioFormat: r.audioFormat)
    }

    public var hasAudio: Bool { audioFormat != nil || (audioChannels ?? 0) > 0 }
}

/// A reason the engine would refuse the job. The inspector prevents these; if one is stored anyway the
/// card says "Fix settings" and the queue skips the job (it never reaches the engine).
public enum JobIssue: Equatable, Sendable {
    case trimStartNegative
    case trimNotBeforeOut
    case trimOutPastEnd(duration: Double)
    case aacTooManyChannels(Int)
    case copyWithAAC
    case copyWithGeometry
    case copyWithColour
    case copyWithConform
    case conformRateUnsupported(Double)
    case bitrateOutOfRange(Double)
    case keyframeOutOfRange(Double)
    case copyWithRateControl
    case proResWithRateControl

    public var isTrim: Bool {
        switch self {
        case .trimStartNegative, .trimNotBeforeOut, .trimOutPastEnd: true
        default: false
        }
    }

    /// Belongs to the Video section's Bitrate / Keyframe fields.
    public var isRate: Bool {
        switch self {
        case .bitrateOutOfRange, .keyframeOutOfRange, .copyWithRateControl, .proResWithRateControl: true
        default: false
        }
    }

    /// One plain sentence for the red line under the controls.
    public var message: String {
        switch self {
        case .trimStartNegative:
            "In is before the start of the file. Nothing will be encoded until it is fixed."
        case .trimNotBeforeOut:
            "In must be before Out. Nothing will be encoded until it is fixed."
        case .trimOutPastEnd(let d):
            "Out is past the end of the file (\(FrameGrid.format(d))). Nothing will be encoded until it is fixed."
        case .aacTooManyChannels(let n):
            "AAC keeps up to 8 channels and this source has \(n). Copy the audio or drop it."
        case .copyWithAAC:
            "Copy video never re-encodes, sound included: choose Copy or None for the audio."
        case .copyWithGeometry:
            "Copy video cannot resize or crop."
        case .copyWithColour:
            "Copy video cannot change colour tags."
        case .copyWithConform:
            "Copy video cannot change the frame rate."
        case .conformRateUnsupported(let f):
            "\(Readable.fps(f)) is not a supported frame rate."
        case .bitrateOutOfRange(let b):
            "Bitrate \(Readable.mbps(b)) is outside \(RateFields.text(RateControl.bitrateRangeMbps.lowerBound))–\(Readable.mbps(RateControl.bitrateRangeMbps.upperBound)). Clear the field for auto."
        case .keyframeOutOfRange(let k):
            "Keyframe interval \(RateFields.text(k)) s is outside \(RateFields.text(RateControl.keyframeRangeSeconds.lowerBound))–\(RateFields.text(RateControl.keyframeRangeSeconds.upperBound)) s. Clear the field for auto."
        case .copyWithRateControl:
            "Copy video has no bitrate or keyframe setting. Clear them or pick a codec."
        case .proResWithRateControl:
            "ProRes has a fixed data rate: it takes no bitrate or keyframe setting."
        }
    }

    /// Short text for the card's red tag.
    public var tagText: String {
        switch self {
        case .trimStartNegative: "trim in before the start"
        case .trimNotBeforeOut: "trim in after out"
        case .trimOutPastEnd: "trim out past the end"
        case .aacTooManyChannels(let n): "AAC: \(n) channels"
        case .copyWithAAC: "copy video + AAC"
        case .copyWithGeometry: "copy video + size/crop"
        case .copyWithColour: "copy video + colour"
        case .copyWithConform: "copy video + frame rate"
        case .conformRateUnsupported(let f): "\(Readable.fps(f)) unsupported"
        case .bitrateOutOfRange(let b): "bitrate \(Readable.mbps(b)) out of range"
        case .keyframeOutOfRange(let k): "keyframe \(RateFields.text(k)) s out of range"
        case .copyWithRateControl: "copy video + bitrate"
        case .proResWithRateControl: "ProRes + bitrate"
        }
    }
}

public enum JobValidation {
    /// Checked in a fixed order; empty = the job may run. Pure: no I/O.
    /// Not checked on purpose: copying compressed audio while trimming. The engine accepts it when the cut lands
    /// within one audio sample and otherwise refuses it with `audioTrimRequiresTranscode` after the fact (measured:
    /// IMG_0777 trim 2.5,4 with audio copy encodes fine), so the UI cannot know in advance; the card shows the refusal.
    public static func issues(settings s: JobSettings, trim: TrimRange?, source: SourceFacts?) -> [JobIssue] {
        var out: [JobIssue] = []
        if let t = trim, let src = source {
            if t.start < -0.0005 {
                out.append(.trimStartNegative)
            } else if t.end > src.duration + 0.0005 {
                out.append(.trimOutPastEnd(duration: src.duration))
            } else if t.start >= t.end - 0.0000005 || !t.start.isFinite || !t.end.isFinite {
                out.append(.trimNotBeforeOut)
            }
        } else if let t = trim, t.start < -0.0005 {
            out.append(.trimStartNegative)
        } else if let t = trim, t.start >= t.end {
            out.append(.trimNotBeforeOut)
        }
        if case .aac = s.audio, let n = source?.audioChannels, n > AACLimits.maxChannels {
            out.append(.aacTooManyChannels(n))
        }
        if s.copyVideo {
            if case .aac = s.audio { out.append(.copyWithAAC) }
            if !s.geometry.isIdentity { out.append(.copyWithGeometry) }
            if s.colorTags.hasAny { out.append(.copyWithColour) }
            if s.conformFPS != nil { out.append(.copyWithConform) }
        }
        if let f = s.conformFPS, ConformRate(fps: f) == nil { out.append(.conformRateUnsupported(f)) }
        if s.bitrateMbps != nil || s.keyframeIntervalSeconds != nil {
            if s.copyVideo { out.append(.copyWithRateControl) }
            else if s.codec.isProRes { out.append(.proResWithRateControl) }
            else {
                if let b = s.bitrateMbps, !(b.isFinite && RateControl.bitrateRangeMbps.contains(b)) { out.append(.bitrateOutOfRange(b)) }
                if let k = s.keyframeIntervalSeconds, !(k.isFinite && RateControl.keyframeRangeSeconds.contains(k)) { out.append(.keyframeOutOfRange(k)) }
            }
        }
        return out
    }
}

public enum AACLimits {
    public static let maxChannels = 8
    /// Offered bitrates, bits/s per stereo pair.
    public static let bitrates = [128_000, 192_000, 256_000, 320_000]
    public static let defaultBitrate = 192_000
}

// MARK: - Frame rates

public enum FrameRates {
    /// The eight engine rates, in the order of the picker. `value` is what goes into `Recipe.conformFPS`
    /// (the engine matches the nominal value within 0.0005 and maps it to the exact rational).
    public static let all: [(label: String, value: Double)] = [
        ("23.976", 23.976), ("24", 24), ("25", 25), ("29.97", 29.97),
        ("30", 30), ("50", 50), ("59.94", 59.94), ("60", 60),
    ]
    public static let defaultRate = 30.0

    public static func label(_ fps: Double) -> String {
        all.first { abs($0.value - fps) <= 0.0005 }?.label ?? Readable.fps(fps).replacingOccurrences(of: " fps", with: "")
    }
}

// MARK: - Card / inspector texts (pure, tested)

public enum CardFacts {
    /// "trim 00:02.500 → 00:06.500" or "whole file".
    public static func trimTag(_ t: TrimRange?, duration: Double?) -> String {
        guard let t else { return "whole file" }
        if let d = duration, t.isWhole(duration: d) { return "whole file" }
        return "trim \(FrameGrid.format(t.start)) → \(FrameGrid.format(t.end))"
    }

    /// Tags of a waiting card, in the mockup's order: trim (only when set), frame rate, audio, copy.
    public static func waitingTags(settings s: JobSettings, trim: TrimRange?, duration: Double?) -> [String] {
        var tags: [String] = []
        if let t = trim, !(duration.map { t.isWhole(duration: $0) } ?? false) { tags.append(trimTag(t, duration: duration)) }
        if s.copyVideo {
            tags.append("no re-encode")
        } else if let f = s.conformFPS {
            tags.append("\(FrameRates.label(f)) fps constant")
        }
        switch s.audio {
        case .aac(let b): tags.append("AAC \(b / 1000)k")
        case .passthrough: if s.copyVideo { tags.append("audio copy") }
        case .none: tags.append("no audio")
        }
        if let b = RateFields.fixedBitrateTag(s) { tags.append(b) }
        if let k = RateFields.fixedKeyframeTag(s) { tags.append(k) }
        return tags
    }

    /// Facts of a finished job. `written` = frames written; conform counts as reported by the engine.
    public static func finishedTags(settings s: JobSettings, written: Int?, dropped: Int?, duplicated: Int?,
                                    videoCopied: Bool, measuredBitrateMbps: Double? = nil) -> [String] {
        var tags: [String] = []
        guard let n = written else { return tags }
        if videoCopied {
            tags.append("\(n) / \(n) frames identical")
        } else if let f = s.conformFPS {
            // written = source frames of the window - skipped + held
            let dr = dropped ?? 0, du = duplicated ?? 0
            tags.append("\(n + dr - du) → \(n) frames")
            tags.append("\(FrameRates.label(f)) fps constant")
            tags.append("\(dr) skipped · \(du) held")
        } else {
            tags.append("\(n)/\(n) frames verified")
        }
        if case .aac(let b) = s.audio { tags.append("AAC \(b / 1000)k") }
        // H.264 / HEVC re-encodes only: what the finished file measures (a copy or ProRes has no such number).
        if !videoCopied, !s.copyVideo, !s.codec.isProRes, let m = RateFields.measuredBitrateTag(measuredBitrateMbps) { tags.append(m) }
        return tags
    }

    /// Inspector summary of the Trim & frame rate section.
    public static func trimSectionSummary(settings s: JobSettings, trim: TrimRange?, duration: Double?, multi: Bool,
                                          invalid: Bool) -> String {
        if invalid { return "trim invalid" }
        // Short enough for the 380 pt inspector header: "as source" is the default and is not spelled out.
        let rate = s.conformFPS.map { "\(FrameRates.label($0)) fps" }
        if multi { return rate.map { "per file · " + $0 } ?? "per file" }
        if let t = trim, !(duration.map { t.isWhole(duration: $0) } ?? false) {
            let d = String(format: "%.3f s", t.duration)
            return rate.map { d + " · " + $0 } ?? d
        }
        return rate ?? "whole file"
    }

    /// Audio section summary: "AAC 256k · 48 kHz stereo", "copy", "none".
    public static func audioSummary(_ a: AudioMode, source: SourceFacts?, sampleRate: Double?) -> String {
        switch a {
        case .passthrough: return "copy"
        case .none: return "none"
        case .aac(let b):
            return "AAC \(b / 1000)k · " + layout(channels: source?.audioChannels, sampleRate: sampleRate, forAAC: true)
        }
    }

    /// "48 kHz stereo", "44.1 kHz 5.1".
    public static func layout(channels: Int?, sampleRate: Double?, forAAC: Bool) -> String {
        var rate = sampleRate
        if forAAC, let r = rate, abs(r - 44_100) > 1, abs(r - 48_000) > 1 { rate = 48_000 }
        let khz = rate.map { r -> String in
            let k = r / 1000
            return (k == k.rounded() ? String(format: "%.0f", k) : String(format: "%.1f", k)) + " kHz"
        }
        let ch: String? = channels.map {
            switch $0 { case 1: "mono"; case 2: "stereo"; case 6: "5.1"; case 8: "7.1"; default: "\($0) ch" }
        }
        return [khz, ch].compactMap { $0 }.joined(separator: " ")
    }
}

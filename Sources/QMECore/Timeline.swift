import Foundation
import AVFoundation
import CoreMedia

// E3 timing: the presented-frame table of a source, trim windows, the
// VFR → CFR conform sampler and exact rational time helpers. Everything here
// is pure (no file IO beyond the sample cursor) so it can be tested directly.

/// Greatest common divisor / least common multiple on Int64.
private func gcd(_ a: Int64, _ b: Int64) -> Int64 { b == 0 ? abs(a) : gcd(b, a % b) }

/// Exact `a + b`. `CMTimeAdd` keeps the larger timescale and rounds when the
/// other does not divide it; here the sum is taken on the least common
/// timescale, and only if that does not fit Int32 does it fall back to `CMTimeAdd`.
func exactSum(_ a: CMTime, _ b: CMTime) -> CMTime {
    if a.timescale == b.timescale {
        return CMTime(value: a.value + b.value, timescale: a.timescale)
    }
    let g = gcd(Int64(a.timescale), Int64(b.timescale))
    let lcm = Int64(a.timescale) / g * Int64(b.timescale)
    guard lcm > 0, lcm <= Int64(Int32.max) else { return CMTimeAdd(a, b) }
    return CMTime(value: a.value * (lcm / Int64(a.timescale)) + b.value * (lcm / Int64(b.timescale)),
                  timescale: Int32(lcm))
}

/// Exact `a - b` (same rule as `exactSum`).
func exactDifference(_ a: CMTime, _ b: CMTime) -> CMTime {
    exactSum(a, CMTime(value: -b.value, timescale: b.timescale))
}

/// One of the supported conform rates as an exact rational: fps = `num / den`.
public struct ConformRate: Sendable, Equatable {
    public let num: Int32
    public let den: Int32

    /// The eight rates the engine supports. Matching is on the nominal value
    /// (23.976, 29.97, 59.94 are the rounded NTSC names) within 0.0005 fps.
    public static let supported: [ConformRate] = [
        ConformRate(num: 24_000, den: 1_001), ConformRate(num: 24, den: 1), ConformRate(num: 25, den: 1),
        ConformRate(num: 30_000, den: 1_001), ConformRate(num: 30, den: 1), ConformRate(num: 50, den: 1),
        ConformRate(num: 60_000, den: 1_001), ConformRate(num: 60, den: 1),
    ]

    public init(num: Int32, den: Int32) { self.num = num; self.den = den }

    public init?(fps: Double) {
        guard fps.isFinite, let match = ConformRate.supported.first(where: { abs(Double($0.num) / Double($0.den) - fps) <= 0.0005 })
        else { return nil }
        self = match
    }

    public var fps: Double { Double(num) / Double(den) }

    /// Output frame instant k/fps as an exact time.
    func instant(_ k: Int) -> CMTime { CMTime(value: Int64(k) * Int64(den), timescale: num) }
    /// One output frame.
    var frameDuration: CMTime { CMTime(value: Int64(den), timescale: num) }

    /// Media timescale the conformed track is written with, so every output PTS
    /// is exactly representable: the numerator itself for the NTSC rates, else a
    /// multiple of it that is at least 600.
    var mediaTimeScale: Int32 {
        num >= 600 ? num : num * Int32((600 + Int(num) - 1) / Int(num))
    }

    /// Number of output frames for a source window of `length`:
    /// the instants k/fps with k/fps < length, i.e. ceil(length × fps).
    func frameCount(length: CMTime) -> Int {
        guard length.isNumeric, length.value > 0 else { return 0 }
        let numerator = Int64(length.value) * Int64(num)
        let denominator = Int64(length.timescale) * Int64(den)
        return Int((numerator + denominator - 1) / denominator)
    }
}

/// One presented video sample of the source, in presentation order.
struct SourceFrame: Sendable {
    /// Presentation time on the movie timeline (edit-list applied).
    var pts: CMTime
    /// Decode time on the media timeline (only ever compared with other DTS).
    var dts: CMTime
    var duration: CMTime
    var isSync: Bool
}

enum SourceFrames {
    /// Every sample the reader presents, in presentation order. A sample is
    /// presented when its media interval overlaps (half-open) the source range
    /// of a non-empty edit segment — the same rule the probe counts with — and
    /// its time is mapped onto the movie timeline through that segment.
    /// Segments that change speed are refused.
    static func load(track: AVAssetTrack, segments: [AVAssetTrackSegment]) throws -> [SourceFrame] {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else {
            throw PipelineError.unreadableAsset("the video track has no sample cursor")
        }
        let mappings = segments.filter { !$0.isEmpty }.map { $0.timeMapping }
        for m in mappings where CMTimeCompare(m.source.duration, m.target.duration) != 0 {
            throw PipelineError.unsupportedSource("the video edit list changes speed")
        }
        var frames: [SourceFrame] = []
        while true {
            if Task.isCancelled { throw PipelineError.cancelled }
            let pts = cursor.presentationTimeStamp
            guard pts.isValid else { break }
            let dur = cursor.currentSampleDuration
            let duration = (dur.isValid && dur != .indefinite) ? dur : .zero
            let end = CMTimeAdd(pts, duration)
            var mapped: CMTime?
            if segments.isEmpty {
                mapped = pts
            } else if let m = mappings.first(where: { CMTimeCompare(pts, $0.source.end) < 0 && CMTimeCompare(end, $0.source.start) > 0 }) {
                mapped = exactSum(pts, exactDifference(m.target.start, m.source.start))
            }
            if let mapped {
                frames.append(SourceFrame(pts: mapped, dts: cursor.decodeTimeStamp, duration: duration,
                                          isSync: cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue))
            }
            if cursor.stepInPresentationOrder(byCount: 1) <= 0 { break }
        }
        return frames
    }
}

/// The resolved source window of a conversion: [start, end) on the movie timeline.
struct TimeWindow: Sendable {
    var start: CMTime
    var end: CMTime
    var isTrimmed: Bool
    var length: CMTime { exactDifference(end, start) }

    func contains(_ pts: CMTime) -> Bool {
        CMTimeCompare(pts, start) >= 0 && CMTimeCompare(pts, end) < 0
    }

    /// Resolve the recipe's trim against the source. Typed refusals, all before
    /// any file exists. Without a trim the window is the whole video content.
    static func resolve(trim: Trim?, videoStart: CMTime, contentEnd: CMTime) throws -> TimeWindow {
        guard let trim else { return TimeWindow(start: videoStart, end: contentEnd, isTrimmed: false) }
        guard trim.start.isNumeric, trim.duration.isNumeric else {
            throw PipelineError.trimInvalid("start and duration must be finite times")
        }
        guard trim.duration.value > 0 else { throw PipelineError.trimDurationInvalid(trim.duration.seconds) }
        guard trim.start.value >= 0 else { throw PipelineError.trimInvalid("start \(trim.start.seconds) s is negative") }
        let start = exactSum(videoStart, trim.start)
        guard CMTimeCompare(start, contentEnd) < 0 else {
            throw PipelineError.trimStartBeyondSource(start: trim.start.seconds,
                                                      sourceDuration: exactDifference(contentEnd, videoStart).seconds)
        }
        let requestedEnd = exactSum(start, trim.duration)
        return TimeWindow(start: start, end: CMTimeCompare(requestedEnd, contentEnd) < 0 ? requestedEnd : contentEnd,
                          isTrimmed: true)
    }
}

/// The conform rule, as a streaming state machine (frames in, frames out).
///
/// Output frame k (0 ≤ k < N, N = ceil(window × fps)) has presentation time
/// `origin + k/fps` and covers [k/fps, (k+1)/fps). It shows the source frame
/// that is current at the MIDDLE of that interval, `origin + (k + ½)/fps`: the
/// last source frame with PTS ≤ that instant (nearest-frame, sample and hold).
/// Sampling at the start of the interval is biased late by construction (a
/// source event appears 0…1 output frame late, measured 0.83 frame at 25 fps);
/// the midpoint bounds the A/V error to ½ output frame. Instants before the
/// first source frame of the window show that first frame. Source frames no
/// instant selects are dropped; instants that select the same source frame as
/// the previous one are duplicates.
struct ConformSampler {
    let rate: ConformRate
    let origin: CMTime
    let total: Int
    private(set) var nextK = 0
    private var held: CMSampleBuffer?
    private(set) var framesRead = 0
    private(set) var framesUsed = 0
    private var heldUsed = false
    /// Half an output frame: where inside the frame the source is sampled.
    let sampleOffset: CMTime

    init(rate: ConformRate, origin: CMTime, windowLength: CMTime) {
        self.rate = rate
        self.origin = origin
        self.sampleOffset = CMTime(value: Int64(rate.den), timescale: rate.num * 2)
        self.total = rate.frameCount(length: windowLength)
    }

    var duplicated: Int { total - framesUsed }
    var dropped: Int { framesRead - framesUsed }

    /// Output instant k on the source timeline.
    func outputTime(_ k: Int) -> CMTime { exactSum(origin, rate.instant(k)) }

    /// Feed the next source frame (presentation order). Returns the output
    /// frames that are now final, as (sample, k): they all show the PREVIOUS
    /// frame, because a frame's interval ends where the next one starts.
    mutating func push(_ frame: CMSampleBuffer, pts: CMTime) -> [(CMSampleBuffer, Int)] {
        var out: [(CMSampleBuffer, Int)] = []
        if let held {
            while nextK < total, CMTimeCompare(exactSum(outputTime(nextK), sampleOffset), pts) < 0 {
                out.append((held, nextK))
                markUsed()
                nextK += 1
            }
        }
        held = frame
        heldUsed = false
        framesRead += 1
        return out
    }

    /// End of stream: the held frame stays until the window ends.
    mutating func flush() -> [(CMSampleBuffer, Int)] {
        var out: [(CMSampleBuffer, Int)] = []
        if let held {
            while nextK < total {
                out.append((held, nextK))
                markUsed()
                nextK += 1
            }
        }
        return out
    }

    private mutating func markUsed() {
        if !heldUsed { heldUsed = true; framesUsed += 1 }
    }
}

/// The same (midpoint) rule on bare times: the source frame index each output instant
/// shows. Used as an independent oracle in tests and by the dry-run counters.
func conformMapping(frames: [CMTime], rate: ConformRate, origin: CMTime, windowLength: CMTime) -> [Int] {
    let total = rate.frameCount(length: windowLength)
    var result: [Int] = []
    var j = 0
    for k in 0..<total {
        let t = exactSum(exactSum(origin, rate.instant(k)), CMTime(value: Int64(rate.den), timescale: rate.num * 2))
        while j + 1 < frames.count, CMTimeCompare(frames[j + 1], t) <= 0 { j += 1 }
        result.append(j)
    }
    return result
}

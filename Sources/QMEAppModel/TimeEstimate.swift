import Foundation
import QMECore

/// Remaining and estimated encode times shown on the queue. Every number comes from measured data:
/// the progress and elapsed time of the running job, or the measured speed of finished jobs of the same kind.
/// With no measurement there is no number (nil), never a guess.
public enum TimeEstimate {
    /// A finished job's measured speed: source seconds encoded per wall-clock second.
    public struct Sample: Equatable, Sendable {
        public var kind: Kind
        public var realtime: Double
        public init(kind: Kind, realtime: Double) { self.kind = kind; self.realtime = realtime }
    }

    /// Jobs of the same kind run at comparable speed: a rewrap, or a re-encode with one codec.
    public struct Kind: Equatable, Sendable {
        public var copyVideo: Bool
        public var codec: OutputCodec
        public init(_ s: JobSettings) { copyVideo = s.copyVideo; codec = s.copyVideo ? .h264 : s.codec }
    }

    /// Minimum measurement before a running job reports a speed (the first moments are not representative).
    public static let minElapsed = 0.5
    public static let minFraction = 0.005

    /// Speed of a running job: source seconds per wall second. nil until enough progress was measured.
    public static func runningRealtime(fraction: Double, elapsed: Double, sourceSeconds: Double) -> Double? {
        guard elapsed > minElapsed, fraction > minFraction, sourceSeconds > 0 else { return nil }
        return fraction * sourceSeconds / elapsed
    }

    /// Wall-clock seconds left for a running job, from its measured progress. nil until measured.
    public static func secondsLeft(fraction: Double, elapsed: Double) -> Double? {
        guard elapsed > minElapsed, fraction > minFraction else { return nil }
        return max(0, (1 - min(fraction, 1)) * elapsed / fraction)
    }

    /// Source seconds a job will encode: the trimmed length, else the whole file. nil without a probed duration.
    public static func workSeconds(duration: Double?, trim: TrimRange?) -> Double? {
        guard let d = duration, d > 0 else { return nil }
        guard let t = trim, !t.isWhole(duration: d), t.duration > 0 else { return d }
        return min(t.duration, d)
    }

    /// The speed to expect for `kind`: the median of the measured speeds of that kind. nil with no sample.
    public static func expectedRealtime(for kind: Kind, samples: [Sample]) -> Double? {
        let v = samples.filter { $0.kind == kind && $0.realtime > 0 }.map(\.realtime).sorted()
        guard !v.isEmpty else { return nil }
        return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
    }

    /// Estimated wall-clock seconds of a waiting job. nil when its length or the speed of its kind is unknown.
    public static func waitingSeconds(duration: Double?, trim: TrimRange?, settings: JobSettings, samples: [Sample]) -> Double? {
        guard let work = workSeconds(duration: duration, trim: trim),
              let rt = expectedRealtime(for: Kind(settings), samples: samples) else { return nil }
        return work / rt
    }

    /// Total of the waiting estimates; nil unless EVERY waiting job has one (a partial sum would understate).
    public static func total(_ estimates: [Double?]) -> Double? {
        guard !estimates.isEmpty, !estimates.contains(where: { $0 == nil }) else { return nil }
        return estimates.reduce(0) { $0 + ($1 ?? 0) }
    }

    /// "42s", "1m10s", "1h05m". Shared by every remaining-time and estimate tag.
    public static func format(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s >= 3600 { return "\(s / 3600)h\(String(format: "%02d", (s % 3600) / 60))m" }
        if s >= 60 { return "\(s / 60)m\(String(format: "%02d", s % 60))s" }
        return "\(s)s"
    }

    /// Queue header: "1 running · 1m43s left · 3 waiting · est. 4m20s". Parts without data are left out.
    public static func summary(running: Int, secondsLeft: Double?, waiting: Int, waitingEstimate: Double?) -> String? {
        var parts: [String] = []
        if running > 0 {
            parts.append("\(running) running")
            if let left = secondsLeft { parts.append("\(format(left)) left") }
        }
        if waiting > 0 {
            parts.append("\(waiting) waiting")
            if let e = waitingEstimate { parts.append("est. \(format(e))") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

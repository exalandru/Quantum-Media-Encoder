import Foundation
import AVFoundation
import CoreMedia

/// Shared state of one conversion: the first error, the user's cancel, and the
/// reader/writer objects that must be torn down on either. All access is
/// lock-protected; lanes run on their own serial queues.
final class Job: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var readers: [AVAssetReader] = []
    private var started = false
    private var cancelRequested = false
    private var firstError: Error?

    func attach(writer: AVAssetWriter, readers: [AVAssetReader]) {
        lock.lock(); defer { lock.unlock() }
        self.writer = writer
        self.readers = readers
    }

    /// Called right after `startWriting()`. Returns after applying a cancel
    /// that arrived before the writer could be cancelled.
    func markStarted() {
        lock.lock()
        started = true
        let pending = cancelRequested
        lock.unlock()
        if pending { tearDown() }
    }

    /// User cancel (Task cancellation). Safe from any thread, at any time.
    func cancel() {
        lock.lock()
        cancelRequested = true
        let live = started
        lock.unlock()
        if live { tearDown() }
    }

    /// First failure wins; everything else is torn down so the sibling lane
    /// is released instead of waiting for a writer that will never drain.
    func fail(_ error: Error) {
        lock.lock()
        let first = firstError == nil
        if first { firstError = error }
        lock.unlock()
        if first { tearDown() }
    }

    var userCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelRequested }
    var error: Error? { lock.lock(); defer { lock.unlock() }; return firstError }
    var shouldStop: Bool { lock.lock(); defer { lock.unlock() }; return cancelRequested || firstError != nil }

    /// Cancels readers and the writer. Idempotent.
    func tearDown() {
        lock.lock()
        let readers = self.readers
        let writer = self.writer
        lock.unlock()
        for reader in readers where reader.status == .reading { reader.cancelReading() }
        if let writer, writer.status == .writing { writer.cancelWriting() }
    }
}

/// Throttled progress reporter: forwards only increases of at least 0.5 %.
final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1.0
    private let sink: (@Sendable (Double) -> Void)?
    init(_ sink: (@Sendable (Double) -> Void)?) { self.sink = sink }

    func report(_ fraction: Double, force: Bool = false) {
        guard let sink else { return }
        let value = min(max(fraction, 0), 1)
        lock.lock()
        let emit = force || value - last >= 0.005
        if emit { last = value }
        lock.unlock()
        if emit { sink(value) }
    }
}

/// One track copy loop: an AVAssetReaderOutput feeding one AVAssetWriterInput
/// from `requestMediaDataWhenReady(on:)` on its own serial queue (Apple's
/// pattern). Video and audio lanes never block each other, which is what
/// removes the single-thread interleave deadlock.
final class Lane: @unchecked Sendable {
    let output: AVAssetReaderOutput
    let input: AVAssetWriterInput
    private let writer: AVAssetWriter
    private let queue: DispatchQueue
    private let onSample: (@Sendable (CMSampleBuffer, Int) throws -> Void)?
    /// Optional per-sample transform applied just before the append (the E2
    /// filter chain). Timing must be preserved by the transform.
    private let mapSample: (@Sendable (CMSampleBuffer) throws -> CMSampleBuffer)?
    private var pending: CMSampleBuffer?
    private var finished = false
    private(set) var count = 0
    private(set) var maxEnd = CMTime.invalid

    init(name: String, output: AVAssetReaderOutput, input: AVAssetWriterInput, writer: AVAssetWriter, first: CMSampleBuffer?,
         onSample: (@Sendable (CMSampleBuffer, Int) throws -> Void)? = nil,
         mapSample: (@Sendable (CMSampleBuffer) throws -> CMSampleBuffer)? = nil) {
        self.mapSample = mapSample
        self.output = output
        self.input = input
        self.writer = writer
        self.pending = first
        self.onSample = onSample
        self.queue = DispatchQueue(label: "qme.lane.\(name)")
    }

    func start(job: Job, group: DispatchGroup) {
        group.enter()
        input.requestMediaDataWhenReady(on: queue) { [self] in
            while input.isReadyForMoreMediaData {
                if job.shouldStop { finish(group); return }
                let next: CMSampleBuffer?
                if let first = pending {
                    next = first
                    pending = nil
                } else {
                    next = output.copyNextSampleBuffer()
                }
                // nil = end of stream OR reader failure/cancel; the caller
                // inspects the reader status after the join.
                guard let sample = next else { finish(group); return }
                // Marker-only buffers carry no media — not samples.
                if CMSampleBufferGetNumSamples(sample) == 0 { continue }
                let outgoing: CMSampleBuffer
                do {
                    try onSample?(sample, count)
                    outgoing = try mapSample?(sample) ?? sample
                } catch {
                    job.fail(error)
                    finish(group)
                    return
                }
                guard input.append(outgoing) else {
                    job.fail(PipelineError.writeFailed("append refused by writer: " + (writerError ?? "unknown")))
                    finish(group)
                    return
                }
                count += 1
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let duration = CMSampleBufferGetDuration(sample)
                let end = duration.isValid ? CMTimeAdd(pts, duration) : pts
                if !maxEnd.isValid || CMTimeCompare(end, maxEnd) > 0 { maxEnd = end }
            }
        }
    }

    private var writerError: String? { writer.error?.localizedDescription }

    private func finish(_ group: DispatchGroup) {
        guard !finished else { return }
        finished = true
        input.markAsFinished()
        group.leave()
    }
}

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
    private var tornDown = false
    private var stopHandlers: [@Sendable () -> Void] = []

    /// Runs `handler` once the job is torn down (immediately if it already was).
    /// A lane whose input stopped being ready (cancelled writer) is not called
    /// again by AVFoundation, so this is how it learns to finish.
    func onStop(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if tornDown { lock.unlock(); handler(); return }
        stopHandlers.append(handler)
        lock.unlock()
    }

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
        let handlers = stopHandlers
        stopHandlers = []
        tornDown = true
        lock.unlock()
        for reader in readers where reader.status == .reading { reader.cancelReading() }
        if let writer, writer.status == .writing { writer.cancelWriting() }
        for handler in handlers { handler() }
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
///
/// A source sample normally becomes one output sample. E3 adds three optional
/// stages: `accept` (a source sample outside the trim window is skipped and
/// not counted as read), `expand` (one source sample → any number of output
/// samples: the conform duplicates) and `flush` (outputs still owed at end of
/// stream). Outputs wait in `outgoing`, so the writer is only ever appended to
/// while it is ready.
final class Lane: @unchecked Sendable {
    let output: AVAssetReaderOutput
    let input: AVAssetWriterInput
    private let writer: AVAssetWriter
    private let queue: DispatchQueue
    private let onSample: (@Sendable (CMSampleBuffer, Int) throws -> Void)?
    /// Optional per-sample transform applied just before the append (the E2
    /// filter chain). Timing must be preserved by the transform.
    private let mapSample: (@Sendable (CMSampleBuffer) throws -> CMSampleBuffer)?
    private let accept: (@Sendable (CMSampleBuffer) -> Bool)?
    private let expand: (@Sendable (CMSampleBuffer) throws -> [CMSampleBuffer])?
    private let flush: (@Sendable () throws -> [CMSampleBuffer])?
    private let onAppend: (@Sendable (CMSampleBuffer, Int) -> Void)?
    private var pending: CMSampleBuffer?
    private var outgoing: [CMSampleBuffer] = []
    private var outgoingHead = 0
    private var drained = false
    private var finished = false
    /// Samples appended to the writer.
    private(set) var count = 0
    /// Source samples taken from the reader (after `accept`).
    private(set) var readCount = 0
    private(set) var maxEnd = CMTime.invalid

    init(name: String, output: AVAssetReaderOutput, input: AVAssetWriterInput, writer: AVAssetWriter, first: CMSampleBuffer?,
         accept: (@Sendable (CMSampleBuffer) -> Bool)? = nil,
         onSample: (@Sendable (CMSampleBuffer, Int) throws -> Void)? = nil,
         mapSample: (@Sendable (CMSampleBuffer) throws -> CMSampleBuffer)? = nil,
         expand: (@Sendable (CMSampleBuffer) throws -> [CMSampleBuffer])? = nil,
         flush: (@Sendable () throws -> [CMSampleBuffer])? = nil,
         onAppend: (@Sendable (CMSampleBuffer, Int) -> Void)? = nil) {
        self.mapSample = mapSample
        self.accept = accept
        self.expand = expand
        self.flush = flush
        self.onAppend = onAppend
        self.output = output
        self.input = input
        self.writer = writer
        self.pending = first
        self.onSample = onSample
        self.queue = DispatchQueue(label: "qme.lane.\(name)")
    }

    func start(job: Job, group: DispatchGroup) {
        group.enter()
        job.onStop { [self] in queue.async { [self] in finish(group) } }
        input.requestMediaDataWhenReady(on: queue) { [self] in
            while input.isReadyForMoreMediaData {
                if job.shouldStop { finish(group); return }
                // 1. Outputs already produced go first.
                if outgoingHead < outgoing.count {
                    let sample = outgoing[outgoingHead]
                    outgoingHead += 1
                    if outgoingHead == outgoing.count { outgoing.removeAll(keepingCapacity: true); outgoingHead = 0 }
                    guard input.append(sample) else {
                        job.fail(WriteErrors.classify(writer.error, folder: writer.outputURL.deletingLastPathComponent(),
                                                      detail: "append refused by the writer"))
                        finish(group)
                        return
                    }
                    onAppend?(sample, count)
                    count += 1
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    let duration = CMSampleBufferGetDuration(sample)
                    let end = duration.isValid ? CMTimeAdd(pts, duration) : pts
                    if !maxEnd.isValid || CMTimeCompare(end, maxEnd) > 0 { maxEnd = end }
                    continue
                }
                if drained { finish(group); return }
                // 2. Next source sample.
                let next: CMSampleBuffer?
                if let first = pending {
                    next = first
                    pending = nil
                } else {
                    next = output.copyNextSampleBuffer()
                }
                // nil = end of stream OR reader failure/cancel; the caller
                // inspects the reader status after the join.
                guard let sample = next else {
                    do {
                        outgoing.append(contentsOf: try flush?() ?? [])
                    } catch {
                        job.fail(error)
                        finish(group)
                        return
                    }
                    drained = true
                    // Nothing owed (always the case after a reader failure or cancel): finish now, the
                    // writer may never report ready again.
                    if outgoingHead >= outgoing.count { finish(group); return }
                    continue
                }
                // Marker-only buffers carry no media — not samples.
                if CMSampleBufferGetNumSamples(sample) == 0 { continue }
                if let accept, !accept(sample) { continue }
                do {
                    try onSample?(sample, readCount)
                    readCount += 1
                    if let expand {
                        outgoing.append(contentsOf: try expand(sample))
                    } else {
                        outgoing.append(try mapSample?(sample) ?? sample)
                    }
                } catch {
                    job.fail(error)
                    finish(group)
                    return
                }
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

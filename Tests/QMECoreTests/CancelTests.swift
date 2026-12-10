import XCTest
import AVFoundation
import CoreMedia
@testable import QMECore

/// A cancel is honoured at the next stage / sample, also in the stretches that read the file back.
/// Pass criteria are structural (what ran, what is on disk); the only waiting is on the job's own completion.
final class CancelTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-cancel-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _task: Task<ConvertResult, Error>?
        private var _calls = 0
        private var _stages: [PipelineEvent.Stage] = []
        private var cancelRequested = false
        /// Attaching the task applies a cancel requested before it was attached.
        func attach(_ task: Task<ConvertResult, Error>) {
            lock.lock(); _task = task; let pending = cancelRequested; lock.unlock()
            if pending { task.cancel() }
        }
        func cancel() {
            lock.lock(); cancelRequested = true; let t = _task; lock.unlock()
            t?.cancel()
        }
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        var stages: [PipelineEvent.Stage] { lock.lock(); defer { lock.unlock() }; return _stages }
        func call() { lock.lock(); _calls += 1; lock.unlock() }
        func stage(_ s: PipelineEvent.Stage) { lock.lock(); _stages.append(s); lock.unlock() }
    }

    private func makeSource(frames: Int = 30) async throws -> URL {
        var spec = ClipSpec()
        spec.frames = frames
        spec.tags = tags709
        let u = dir.appendingPathComponent("source.mov")
        try await makeClip(at: u, spec)
        return u
    }

    /// The task starts inside the closure, so the hook can reach it; completion is awaited on the task itself.
    private func runCancelled(_ source: URL, recipe: Recipe, dest: String, hooks: PipelineHooks,
                              box: Box, events: (@Sendable (PipelineEvent) -> Void)? = nil) async {
        let destination = dir.appendingPathComponent(dest)
        let task = Task { () throws -> ConvertResult in
            try await Pipeline.run(url: source, recipe: recipe, destination: destination, overwrite: false,
                                   progress: nil, hooks: hooks, events: events)
        }
        box.attach(task)
        do {
            _ = try await task.value
            XCTFail("the job must end cancelled")
        } catch let error as PipelineError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("expected cancelled, got \(error)")
        }
    }

    func testCancelDuringEncodeVerificationStopsTheReadBackAndLeavesNothing() async throws {
        let source = try await makeSource(frames: 30)
        let before = listing(dir)
        let box = Box()
        var hooks = PipelineHooks()
        hooks.onVerifySample = { index in
            box.call()
            if index == 3 { box.cancel() }
        }
        await runCancelled(source, recipe: Recipe(container: .mov, codec: .proRes422HQ), dest: "enc.mov", hooks: hooks, box: box)
        XCTAssertEqual(box.calls, 4, "the read-back stopped at the sample after the cancel (30 frames would be read otherwise)")
        XCTAssertEqual(listing(dir), before, "no output and no .part")
    }

    func testCancelDuringCopyVerificationStopsTheByteComparisonAndLeavesNothing() async throws {
        let source = try await makeSource(frames: 30)
        let before = listing(dir)
        let box = Box()
        var hooks = PipelineHooks()
        hooks.onVerifySample = { index in
            box.call()
            if index == 3 { box.cancel() }
        }
        await runCancelled(source, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .none, copyVideo: true),
                           dest: "copy.mov", hooks: hooks, box: box)
        XCTAssertEqual(box.calls, 3, "the comparison stopped at the sample after the cancel (samples 1...3 reached the hook)")
        XCTAssertEqual(listing(dir), before, "no output and no .part")
    }

    func testCancelBeforeTheLanesStartStopsAtTheNextStage() async throws {
        let source = try await makeSource(frames: 30)
        let before = listing(dir)
        let box = Box()
        var hooks = PipelineHooks()
        hooks.onVideoSample = { _ in box.call() }
        // Cancel as soon as the probe stage is reported; the next stage check must end the job.
        await runCancelled(source, recipe: Recipe(container: .mov, codec: .proRes422HQ), dest: "pre.mov", hooks: hooks, box: box) { event in
            box.stage(event.stage)
            if event.stage == .probe { box.cancel() }
        }
        XCTAssertEqual(box.calls, 0, "no video sample was appended")
        XCTAssertFalse(box.stages.contains(.plan), "the plan stage was never reached: \(box.stages)")
        XCTAssertFalse(box.stages.contains(.write), "no writer was opened: \(box.stages)")
        XCTAssertEqual(listing(dir), before)
    }

    /// The `.write` event is the last one before the export session is started: the cancel is already pending
    /// when the stop handler is registered. The export must not start and the session must not be touched.
    func testCancelAtTheWriteEventOfACopyJobEndsCancelledWithoutStartingTheExport() async throws {
        let source = try await makeSource(frames: 30)
        let before = listing(dir)
        let box = Box()
        var hooks = PipelineHooks()
        hooks.onExportProgress = { _ in box.call() }
        await runCancelled(source, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .none, copyVideo: true),
                           dest: "copy.mov", hooks: hooks, box: box) { event in
            box.stage(event.stage)
            if event.stage == .write { box.cancel() }
        }
        XCTAssertTrue(box.stages.contains(.write), "the cancel was issued at the write event: \(box.stages)")
        XCTAssertEqual(box.calls, 0, "the export never reported progress")
        XCTAssertEqual(listing(dir), before, "no output and no .part")
    }

    /// A cancel issued from the first progress report of the running export ends the job cancelled.
    func testCancelDuringTheExportOfACopyJobEndsCancelledAndLeavesNothing() async throws {
        var spec = ClipSpec()
        spec.frames = 90; spec.width = 960; spec.height = 540; spec.noise = true; spec.tags = tags709
        let source = dir.appendingPathComponent("source.mov")
        try await makeClip(at: source, spec)
        let before = listing(dir)
        let box = Box()
        var hooks = PipelineHooks()
        hooks.onExportProgress = { _ in box.call(); box.cancel() }
        await runCancelled(source, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .none, copyVideo: true),
                           dest: "copy.mov", hooks: hooks, box: box)
        XCTAssertGreaterThanOrEqual(box.calls, 1, "the cancel was issued by a progress report of the running export")
        XCTAssertEqual(listing(dir), before, "no output and no .part")
    }
}

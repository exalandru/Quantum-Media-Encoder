import XCTest
import QMECore
@testable import QMEAppModel

private func settings(_ codec: OutputCodec = .proRes422HQ, geometry: GeometrySettings = GeometrySettings()) -> JobSettings {
    JobSettings(codec: codec, container: codec.isProRes ? .mov : .mp4, geometry: geometry)
}

private func stored(_ state: JobState, source: String = "/src/a.mov", output: String? = nil) -> StoredJob {
    let s = settings()
    return StoredJob(id: UUID(), sourcePath: source, presetID: "prores422hq", presetName: "ProRes 422 HQ — Master",
                     presetBaseline: s, settings: s, destinationPath: "/dest", state: state, reason: "old",
                     framesVerified: 10, outputPath: output, outputBytes: 99, realtime: 2)
}

private func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("qme-tests-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

// MARK: - Queue store

final class QueueStoreTests: XCTestCase {
    func testSnapshotRoundTripsThroughJSON() throws {
        var g = GeometrySettings(width: 1920, height: 1080, fit: .fill, cropLeft: 2)
        g.cropBottom = 4
        let s = settings(.hevc, geometry: g)
        let job = StoredJob(id: UUID(), sourcePath: "/x/y.mov", presetID: "hevc", presetName: "HEVC — Delivery",
                            presetBaseline: Preset.builtIn[3].settings, settings: s, destinationPath: nil, state: .done,
                            reason: nil, framesVerified: 240, outputPath: "/x/y – HEVC.mp4", outputBytes: 1234, realtime: 3.5)
        let data = try JSONFileStore<QueueSnapshot>.encode(QueueSnapshot(jobs: [job]))
        let back = try JSONFileStore<QueueSnapshot>.decode(data)
        XCTAssertEqual(back.jobs, [job])
        XCTAssertEqual(back.jobs[0].settings.geometry.fit, .fill)
    }

    func testRunningComesBackWaitingAndReprobed() {
        let r = QueueRestore.restore(QueueSnapshot(jobs: [stored(.running, output: "/dest/a – ProRes 422 HQ.mov")]),
                                     sourceExists: { _ in true })
        XCTAssertEqual(r[0].job.state, .waiting)
        XCTAssertTrue(r[0].needsProbe)
        XCTAssertNil(r[0].job.outputPath)
        XCTAssertNil(r[0].job.reason)
        XCTAssertEqual(r[0].interruptedOutput, "/dest/a – ProRes 422 HQ.mov")
    }

    func testQueuedProbingWaitingAllRestoreAsWaiting() {
        let r = QueueRestore.restore(QueueSnapshot(jobs: [stored(.queued), stored(.probing), stored(.waiting)]),
                                     sourceExists: { _ in true })
        XCTAssertEqual(r.map(\.job.state), [.waiting, .waiting, .waiting])
        XCTAssertNil(r[0].interruptedOutput)
    }

    func testMissingSourceFailsUnfinishedJobs() {
        let r = QueueRestore.restore(QueueSnapshot(jobs: [stored(.waiting), stored(.running, output: "/d/o.mov")]),
                                     sourceExists: { _ in false })
        XCTAssertEqual(r.map(\.job.state), [.failed, .failed])
        XCTAssertEqual(r[0].job.reason, Plain.missingSource(path: "/src/a.mov"))
        XCTAssertFalse(r[0].needsProbe)
        XCTAssertEqual(r[1].interruptedOutput, "/d/o.mov", "a stale part is cleaned even when the source is gone")
    }

    func testFinishedJobsKeepResultFacts() {
        var f = stored(.failed); f.reason = "Invalid crop/size: x"
        let r = QueueRestore.restore(QueueSnapshot(jobs: [stored(.done, output: "/d/o.mov"), f, stored(.refused)]),
                                     sourceExists: { _ in true })
        XCTAssertEqual(r.map(\.job.state), [.done, .failed, .refused])
        XCTAssertEqual(r[0].job.framesVerified, 10)
        XCTAssertEqual(r[0].job.outputPath, "/d/o.mov")
        XCTAssertEqual(r[0].job.outputBytes, 99)
        XCTAssertEqual(r[1].job.reason, "Invalid crop/size: x")
    }

    func testFinishedJobWithMissingSourceStaysDone() {
        let r = QueueRestore.restore(QueueSnapshot(jobs: [stored(.done)]), sourceExists: { _ in false })
        XCTAssertEqual(r[0].job.state, .done)
        XCTAssertFalse(r[0].needsProbe)
    }

    func testPartNameMirrorsEngine() {
        XCTAssertEqual(StaleOutput.partPath(forOutput: "/a/b/clip – HEVC.mp4"), "/a/b/clip – HEVC.part.mp4")
    }

    func testRemovePartDeletesOnlyExactEnginePartName() throws {
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }
        let out = d.appendingPathComponent("a – HEVC.mp4").path
        let part = d.appendingPathComponent("a – HEVC.part.mp4")
        let other = d.appendingPathComponent("a – HEVC.part.mov")   // not the engine's name
        let final = d.appendingPathComponent("a – HEVC.mp4")
        for u in [part, other, final] { try Data([1]).write(to: u) }
        XCTAssertTrue(StaleOutput.removePart(forOutput: out))
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.path))
        XCTAssertFalse(StaleOutput.removePart(forOutput: out), "already gone")
    }

    func testAtomicSaveAndLoad() throws {
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }
        let store = JSONFileStore<QueueSnapshot>(url: d.appendingPathComponent("sub/queue.json"))
        XCTAssertNil(store.load())
        try store.save(QueueSnapshot(jobs: [stored(.waiting)]))
        XCTAssertEqual(store.load()?.jobs.count, 1)
        try store.save(QueueSnapshot(jobs: []))
        XCTAssertEqual(store.load()?.jobs.count, 0)
        let files = try FileManager.default.contentsOfDirectory(atPath: d.appendingPathComponent("sub").path)
        XCTAssertEqual(files, ["queue.json"], "no temp file left behind")
    }

    func testCorruptFileIsMovedAsideNotOverwritten() throws {
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("queue.json")
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(JSONFileStore<QueueSnapshot>(url: url).load())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWriteGateAllowsOneWritePerSecond() {
        var gate = WriteGate()
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(gate.delay(now: t0), 0)
        gate.didWrite(at: t0)
        XCTAssertEqual(gate.delay(now: t0.addingTimeInterval(0.25)), 0.75, accuracy: 0.001)
        XCTAssertEqual(gate.delay(now: t0.addingTimeInterval(1.5)), 0)
    }

    func testStoreLocationDebugArgumentWins() {
        let support = URL(fileURLWithPath: "/Users/u/Library/Application Support")
        XCTAssertEqual(StoreLocation.resolve(arguments: ["QME", "--store-dir", "/tmp/s"], bundleID: "b.id", applicationSupport: support).path, "/tmp/s")
        XCTAssertEqual(StoreLocation.resolve(arguments: ["QME"], bundleID: "b.id", applicationSupport: support).path,
                       "/Users/u/Library/Application Support/b.id")
        XCTAssertEqual(StoreLocation.resolve(arguments: ["QME", "--store-dir"], bundleID: "b.id", applicationSupport: support).path,
                       "/Users/u/Library/Application Support/b.id", "a dangling flag is ignored")
    }
}

// MARK: - Presets

final class PresetLibraryTests: XCTestCase {
    func testBuiltInsAreReadOnly() {
        var lib = PresetLibrary()
        XCTAssertFalse(lib.delete("hevc"))
        XCTAssertFalse(lib.rename("hevc", to: "x"))
        XCTAssertEqual(lib.all.count, 5)
    }

    func testAddDuplicateRenameDelete() {
        var lib = PresetLibrary()
        let p = lib.add(name: "  My look  ", settings: settings(.h264))!
        XCTAssertEqual(p.name, "My look")
        XCTAssertFalse(p.isBuiltIn)
        XCTAssertNil(lib.add(name: "   ", settings: settings()))
        let d = lib.duplicate(p.id)!
        XCTAssertEqual(d.name, "My look copy")
        XCTAssertEqual(lib.duplicate(p.id)!.name, "My look copy 2")
        XCTAssertEqual(lib.duplicate("prores422hq")!.name, "ProRes 422 HQ — Master copy")
        XCTAssertTrue(lib.rename(d.id, to: "Renamed"))
        XCTAssertEqual(lib.find(d.id)?.name, "Renamed")
        XCTAssertFalse(lib.rename(d.id, to: " "))
        XCTAssertTrue(lib.delete(p.id))
        XCTAssertNil(lib.find(p.id))
    }

    func testPersistenceRoundTrip() throws {
        var lib = PresetLibrary()
        lib.add(name: "A", settings: settings(.hevc, geometry: GeometrySettings(width: 1280, height: 720, fit: .stretch)))
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }
        let store = JSONFileStore<PresetLibrary>(url: d.appendingPathComponent("presets.json"))
        try store.save(lib)
        let back = store.load()
        XCTAssertEqual(back, lib)
        XCTAssertEqual(back?.user[0].settings.geometry.width, 1280)
    }

    func testDeletedPresetKeepsJobsSettingsAndMarksName() {
        var lib = PresetLibrary()
        let p = lib.add(name: "Mine", settings: settings(.hevc))!
        XCTAssertEqual(lib.resolve(id: p.id, storedName: "Mine").deleted, false)
        lib.delete(p.id)
        let r = lib.resolve(id: p.id, storedName: "Mine")
        XCTAssertEqual(r.name, "Mine")
        XCTAssertTrue(r.deleted)
        // never silently switched: an unknown id never resolves to another preset
        XCTAssertNil(lib.find(p.id))
    }

    func testRenameShowsInResolve() {
        var lib = PresetLibrary()
        let p = lib.add(name: "Mine", settings: settings())!
        lib.rename(p.id, to: "Better")
        XCTAssertEqual(lib.resolve(id: p.id, storedName: "Mine").name, "Better")
    }

    func testOldSettingsWithoutGeometryDecode() throws {
        let json = #"{"codec":"hevc","container":"mp4"}"#
        let s = try JSONDecoder().decode(JobSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.geometry, GeometrySettings())
        XCTAssertEqual(s.audio, .passthrough)
    }
}

// MARK: - Geometry (mirrors the engine's ChainGeometry.resolve cases)

final class GeometryRulesTests: XCTestCase {
    private func v(_ g: GeometrySettings, chroma: String = "422", w: Int = 1920, h: Int = 1080) -> String? {
        GeometryRules.validate(g, sourceWidth: w, sourceHeight: h, chroma: chroma)
    }

    func testIdentityIsValid() { XCTAssertNil(v(GeometrySettings())) }

    func testNegativeCropRefused() {
        XCTAssertNotNil(v(GeometrySettings(cropLeft: -1)))
    }

    func testCropMustLeaveAtLeast2x2() {
        XCTAssertNil(v(GeometrySettings(cropLeft: 959, cropRight: 959), w: 1920))        // 2 wide left
        let msg = v(GeometrySettings(cropLeft: 960, cropRight: 959), w: 1920)             // 1 wide left
        XCTAssertEqual(msg, "This crop leaves 1×1080 of 1920×1080; at least 2×2 must remain.")
        XCTAssertNotNil(v(GeometrySettings(cropTop: 600, cropBottom: 600)))
    }

    func testMaxEdge8192() {
        XCTAssertNil(v(GeometrySettings(width: 8192, height: 8192)))
        XCTAssertNotNil(v(GeometrySettings(width: 8194, height: 1080)))
        XCTAssertNotNil(v(GeometrySettings(width: 1920, height: 8194)))
    }

    func testBelow2x2Refused() {
        XCTAssertNotNil(v(GeometrySettings(width: 0, height: 1080)))
        XCTAssertNotNil(v(GeometrySettings(width: 1920, height: 1)))
    }

    func testEvenWidthFor422And420ButNot444() {
        XCTAssertEqual(v(GeometrySettings(width: 1919, height: 1080), chroma: "422"), "Output width 1919 must be even for 4:2:2 output.")
        XCTAssertEqual(v(GeometrySettings(width: 1919, height: 1080), chroma: "420"), "Output width 1919 must be even for 4:2:0 output.")
        XCTAssertNil(v(GeometrySettings(width: 1919, height: 1079), chroma: "444"))
    }

    func testEvenHeightOnlyFor420() {
        XCTAssertNil(v(GeometrySettings(width: 1920, height: 1079), chroma: "422"))
        XCTAssertEqual(v(GeometrySettings(width: 1920, height: 1079), chroma: "420"), "Output height 1079 must be even for 4:2:0 output.")
    }

    func testOddCroppedSizeCountsAsOutputSize() {
        // 1920 - 1 = 1919 wide cropped, no resize: the output is 1919 wide.
        XCTAssertNotNil(v(GeometrySettings(cropLeft: 1), chroma: "422"))
        XCTAssertNil(v(GeometrySettings(cropLeft: 1), chroma: "444"))
    }

    func testCodecChromaFeedsTheRules() {
        XCTAssertEqual(OutputCodec.hevc.chroma, "420")
        XCTAssertEqual(OutputCodec.proRes422HQ.chroma, "422")
        XCTAssertEqual(OutputCodec.proRes4444.chroma, "444")
    }

    func testRecipeMapping() {
        let g = GeometrySettings(width: 1280, height: nil, fit: .fill, cropLeft: 10, cropRight: 10, cropTop: 4, cropBottom: 4)
        let r = settings(.hevc, geometry: g).recipe(sourceWidth: 1920, sourceHeight: 1080)
        XCTAssertEqual(r.crop, Crop(left: 10, right: 10, top: 4, bottom: 4))
        XCTAssertEqual(r.size, OutputSize(width: 1280, height: 1072))   // empty height = cropped source height
        XCTAssertEqual(r.fit, .fill)
        let none = settings().recipe(sourceWidth: 1920, sourceHeight: 1080)
        XCTAssertNil(none.crop); XCTAssertNil(none.size)
        XCTAssertNil(settings(geometry: GeometrySettings(width: 1280)).recipe(sourceWidth: nil, sourceHeight: nil).size)
    }

    func testLabels() {
        XCTAssertEqual(GeometryRules.label(GeometrySettings(), sourceWidth: 4096, sourceHeight: 2160), "source size")
        XCTAssertEqual(GeometryRules.label(GeometrySettings(width: 1920, height: 1080), sourceWidth: 4096, sourceHeight: 2160), "1920×1080 fit")
        XCTAssertEqual(GeometryRules.label(GeometrySettings(width: 1920, height: 1080, fit: .stretch), sourceWidth: nil, sourceHeight: nil), "1920×1080 stretch")
        XCTAssertEqual(GeometryRules.label(GeometrySettings(cropLeft: 10, cropRight: 10), sourceWidth: 1920, sourceHeight: 1080), "1900×1080 crop")
    }
}

// MARK: - Save timing

final class SaveTimingTests: XCTestCase {
    func testDoneIsPersistedImmediatelyEveryOtherTransitionMayDebounce() {
        XCTAssertEqual(SaveTiming.afterTransition(to: .done), .immediate)
        for s in [JobState.queued, .probing, .waiting, .running, .failed, .refused] {
            XCTAssertEqual(SaveTiming.afterTransition(to: s), .debounced, "\(s)")
        }
    }

    /// A snapshot written at the moment of publication restores the job as done with its output, not as a
    /// running job whose clip would be encoded again.
    func testSnapshotWrittenAtFinishRestoresDoneWithoutReencode() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JSONFileStore<QueueSnapshot>(url: dir.appendingPathComponent("queue.json"))
        try store.save(QueueSnapshot(jobs: [stored(.done, output: "/dest/a – ProRes 422 HQ.mov")]))
        let r = QueueRestore.restore(try XCTUnwrap(store.load()), sourceExists: { _ in true })
        XCTAssertEqual(r[0].job.state, .done)
        XCTAssertEqual(r[0].job.outputPath, "/dest/a – ProRes 422 HQ.mov")
        XCTAssertNil(r[0].interruptedOutput)
    }
}

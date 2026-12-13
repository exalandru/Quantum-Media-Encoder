import XCTest
import QMECore
@testable import QMEAppModel

/// E8: a file from a newer version is never moved or rewritten; one unreadable entry does not cost the others.
final class TolerantFileStoreTests: XCTestCase {
    private var dir: URL!
    private var queueURL: URL { dir.appendingPathComponent("queue.json") }
    private var presetsURL: URL { dir.appendingPathComponent("presets.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("qme-tolerant-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func queueStore() -> TolerantFileStore<StoredJob> {
        TolerantFileStore(url: queueURL, arrayKey: "jobs", version: QueueSnapshot.currentVersion, subject: .queue)
    }
    private func presetStore() -> TolerantFileStore<Preset> {
        TolerantFileStore(url: presetsURL, arrayKey: "user", version: nil, subject: .presets)
    }
    private func job(_ name: String) -> StoredJob {
        let s = JobSettings(codec: .proRes422HQ, container: .mov)
        return StoredJob(id: UUID(), sourcePath: "/src/\(name).mov", presetID: "prores422hq", presetName: "ProRes 422 HQ — Master",
                         presetBaseline: s, settings: s, state: .done)
    }
    private func directoryListing() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }

    /// Hand-written: a queue of format 2 with a codec and a key this build has never heard of.
    private let newerQueue = """
    {"version": 2, "jobs": [ {"id": "0F1E2D3C-0000-4000-8000-000000000001", "sourcePath": "/a.mov", "codec": "av1", "futureKey": {"x": [1, 2.5, null]}} ], "queueColour": "teal"}
    """

    func testNewerQueueIsNeverMovedOrRewrittenByALoadSaveCycle() throws {
        let original = Data(newerQueue.utf8)
        try original.write(to: queueURL)
        let store = queueStore()
        let items = store.load()
        XCTAssertTrue(items.isEmpty, "the app starts with an empty queue in memory")
        XCTAssertEqual(store.status, .newerVersion(2))
        XCTAssertEqual(store.notice, "The saved queue was written by a newer version of Quantum Media Encoder. Update the app to see it.")
        try store.save([job("new")])        // what the app does after the user adds a file
        try store.save([])
        XCTAssertEqual(try Data(contentsOf: queueURL), original, "byte-identical after load and save")
        XCTAssertEqual(try directoryListing(), ["queue.json"], "no .corrupt, no temp file")
    }

    func testReadableQueueStillLoadsAndSavesAsBefore() throws {
        let store = queueStore()
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertEqual(store.status, .missing)
        XCTAssertNil(store.notice)
        let a = job("a"), b = job("b")
        try store.save([a, b])
        let again = queueStore()
        XCTAssertEqual(again.load(), [a, b])
        XCTAssertNil(again.notice)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: queueURL)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: JSONFileStore<QueueSnapshot>.encode(QueueSnapshot(jobs: [a, b]))) as? NSDictionary,
                       "same document as the previous store wrote")
    }

    func testAnUnreadableJobIsSkippedCountedAndWrittenBackInPlace() throws {
        let good1 = job("one"), good2 = job("two")
        let encode = { (j: StoredJob) in String(decoding: try JSONFileStore<StoredJob>.encode(j), as: UTF8.self) }
        let bad = #"{"id": "0F1E2D3C-0000-4000-8000-000000000009", "sourcePath": "/bad.mov", "settings": {"codec": "av1"}, "note": "kept"}"#
        let file = "{\"version\": 1, \"jobs\": [\(try encode(good1)), \(bad), \(try encode(good2))]}"
        try Data(file.utf8).write(to: queueURL)

        let store = queueStore()
        XCTAssertEqual(store.load(), [good1, good2])
        XCTAssertEqual(store.skipped.map(\.index), [1])
        XCTAssertEqual(store.notice, "1 saved job could not be read.")

        let extra = job("three")
        try store.save([good1, good2, extra])       // a rewrite by this version

        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: queueURL)) as? [String: Any])
        XCTAssertEqual(root["version"] as? Int, 1)
        let jobs = try XCTUnwrap(root["jobs"] as? [[String: Any]])
        XCTAssertEqual(jobs.count, 4)
        XCTAssertEqual(jobs[1] as NSDictionary, try JSONSerialization.jsonObject(with: Data(bad.utf8)) as? NSDictionary, "same entry, same position")
        XCTAssertEqual(jobs.map { $0["sourcePath"] as? String }, ["/src/one.mov", "/bad.mov", "/src/two.mov", "/src/three.mov"])

        let reread = queueStore()
        XCTAssertEqual(reread.load(), [good1, good2, extra])
        XCTAssertEqual(reread.notice, "1 saved job could not be read.")
        XCTAssertEqual(try directoryListing(), ["queue.json"])
    }

    func testSeveralSkippedJobsAreCountedInThePlural() throws {
        let file = #"{"version": 1, "jobs": [ {"nope": 1}, "text", 7 ]}"#
        try Data(file.utf8).write(to: queueURL)
        let store = queueStore()
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertEqual(store.notice, "3 saved jobs could not be read.")
        try store.save([])
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(contentsOf: queueURL)) as? [String: Any])?["jobs"].map { ($0 as? [Any])?.count }, 3)
    }

    func testADamagedFileIsMovedAsideWithAVisibleLine() throws {
        try Data("not json {".utf8).write(to: queueURL)
        let store = queueStore()
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertEqual(store.status, .damaged)
        XCTAssertEqual(store.notice, "The saved queue could not be read. The file was set aside as queue.json.corrupt and the queue starts empty.")
        XCTAssertEqual(try directoryListing(), ["queue.json.corrupt"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("queue.json.corrupt")), Data("not json {".utf8))
    }

    func testAnUnreadablePresetIsSkippedAndKeptWhenPresetsAreSaved() throws {
        let mine = Preset(id: "user-1", name: "Mine", subtitle: "s", accentHex: Preset.blue,
                          settings: JobSettings(codec: .hevc, container: .mp4))
        let mineJSON = String(decoding: try JSONFileStore<Preset>.encode(mine), as: UTF8.self)
        let bad = #"{"id": "user-2", "name": "From the future", "settings": {"codec": "av1"}}"#
        try Data("{\"user\": [\(bad), \(mineJSON)]}".utf8).write(to: presetsURL)

        let store = presetStore()
        XCTAssertEqual(store.load(), [mine])
        XCTAssertEqual(store.notice, "1 saved preset could not be read.")
        XCTAssertEqual(store.status, .ok)
        try store.save([mine])
        let user = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(contentsOf: presetsURL)) as? [String: Any])?["user"] as? [[String: Any]])
        XCTAssertEqual(user.map { $0["id"] as? String }, ["user-2", "user-1"])
    }

    func testPresetFileHasNoVersionSoNoNewerVersionCanBeRecognised() throws {
        try Data(#"{"version": 99, "user": []}"#.utf8).write(to: presetsURL)
        let store = presetStore()
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertEqual(store.status, .ok, "presets.json has no format version today: only the per-entry half applies")
    }
}

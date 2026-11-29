import XCTest
@testable import QMEAppModel

private func file(_ name: String, dir: String = "") -> ScannedFile {
    let ext = (name as NSString).pathExtension.lowercased()
    return ScannedFile(url: URL(fileURLWithPath: "/r/" + dir + name), subfolder: dir, ext: ext, size: 1, modified: nil)
}

/// 3 mov, 2 mp4, 1 m4v.
private func sample() -> ImportSelection {
    ImportSelection(files: [file("a.mov"), file("b.mov"), file("c.mov"), file("d.mp4"), file("e.mp4"), file("f.m4v")])
}

final class ImportSelectionTests: XCTestCase {
    func testAllCheckedByDefaultAndTypesSortedByFrequency() {
        let s = sample()
        XCTAssertEqual(s.checkedCount, 6)
        XCTAssertEqual(s.types.map(\.ext), ["mov", "mp4", "m4v"])
        XCTAssertEqual(s.types.map(\.total), [3, 2, 1])
        XCTAssertTrue(s.types.allSatisfy { $0.state == .all })
        XCTAssertEqual(s.visibleState, .all)
    }

    func testTypeToggleIsTriStateAndClickingMixedChecksAll() {
        var s = sample()
        s.toggleType("mov")                       // all -> none
        XCTAssertEqual(s.types.first { $0.ext == "mov" }?.state, TriState.none)
        XCTAssertEqual(s.checkedCount, 3)
        s.toggle(file("a.mov").id)                // one mov back: mixed
        let mov = s.types.first { $0.ext == "mov" }
        XCTAssertEqual(mov?.state, .some)
        XCTAssertEqual(mov?.checked, 1)
        s.toggleType("mov")                       // mixed -> all
        XCTAssertEqual(s.types.first { $0.ext == "mov" }?.state, .all)
        XCTAssertEqual(s.checkedCount, 6)
    }

    func testOnlyKeepsExactlyThatType() {
        var s = sample()
        s.only("mp4")
        XCTAssertEqual(s.checkedFiles.map(\.name), ["d.mp4", "e.mp4"])
        XCTAssertEqual(s.types.map(\.checked), [0, 2, 0])
        XCTAssertEqual(s.visibleState, .some)
    }

    func testFilterThenSelectNoneAffectsOnlyFilteredRows() {
        var s = sample()
        s.filter = "MOV"                           // case-insensitive
        XCTAssertEqual(s.visible.count, 3)
        s.selectNoneVisible()
        XCTAssertEqual(s.checkedFiles.map(\.name), ["d.mp4", "e.mp4", "f.m4v"])
        XCTAssertEqual(s.visibleState, TriState.none)
        s.filter = ""                             // back to all rows: mixed
        XCTAssertEqual(s.visibleState, .some)
        s.filter = "d."
        s.selectAllVisible()                      // already checked: unchanged
        XCTAssertEqual(s.checkedCount, 3)
    }

    func testChipCountsIgnoreTheFilter() {
        var s = sample()
        s.filter = "a.mov"
        XCTAssertEqual(s.visible.count, 1)
        XCTAssertEqual(s.types.first { $0.ext == "mov" }?.total, 3)
        XCTAssertEqual(s.totalCount, 6)
    }

    func testHeaderCheckboxEdgeCases() {
        var s = sample()
        s.filter = "zzz"                          // no rows: state none, toggle is a no-op
        XCTAssertEqual(s.visibleState, TriState.none)
        s.toggleVisible()
        XCTAssertEqual(s.checkedCount, 6)
        s.filter = ""
        s.toggleVisible()                         // all -> none
        XCTAssertEqual(s.checkedCount, 0)
        XCTAssertEqual(s.visibleState, TriState.none)
        s.toggle("/r/a.mov")                      // mixed
        XCTAssertEqual(s.visibleState, .some)
        s.toggleVisible()                         // mixed -> all
        XCTAssertEqual(s.visibleState, .all)
        XCTAssertEqual(s.checkedCount, 6)
    }

    func testSingleRowToggleAndImportCountIgnoresFilter() {
        var s = sample()
        s.toggle("/r/f.m4v")
        XCTAssertFalse(s.isChecked("/r/f.m4v"))
        s.filter = "a.mov"
        XCTAssertEqual(s.checkedCount, 5)         // count is live over all files, not the filtered rows
        XCTAssertEqual(s.checkedFiles.count, 5)
    }

    func testRescanKeepsCheckStateOfFilesStillPresent() {
        var s = sample()
        s.toggle("/r/a.mov")
        s.toggle("/r/d.mp4")
        let sub = file("x.mov", dir: "Cam B/")
        s.replaceFiles([file("a.mov"), file("b.mov"), file("d.mp4"), sub])   // c, e, f vanished, x new
        XCTAssertFalse(s.isChecked("/r/a.mov"))
        XCTAssertFalse(s.isChecked("/r/d.mp4"))
        XCTAssertTrue(s.isChecked("/r/b.mov"))
        XCTAssertTrue(s.isChecked(sub.id))        // new file arrives checked
        XCTAssertEqual(s.checkedCount, 2)
        XCTAssertEqual(s.unchecked, ["/r/a.mov", "/r/d.mp4"])
        // A vanished file that comes back is checked again.
        s.replaceFiles([file("a.mov"), file("c.mov")])
        XCTAssertTrue(s.isChecked("/r/c.mov"))
    }

    func testRescanRefreshesFilteredRows() {
        var s = sample()
        s.filter = "cam"
        XCTAssertTrue(s.visible.isEmpty)
        s.replaceFiles([file("a.mov"), file("b.mov", dir: "Cam B/")])
        XCTAssertEqual(s.visible.map(\.name), ["b.mov"])      // the subfolder prefix is searchable
    }

    func testEmptyPoolHasNothingToImport() {
        var s = ImportSelection()
        XCTAssertEqual(s.checkedCount, 0)
        XCTAssertTrue(s.types.isEmpty)
        s.toggleType("mov"); s.only("mov"); s.selectAllVisible()
        XCTAssertEqual(s.visibleState, TriState.none)
    }
}

final class FolderScanTests: XCTestCase {
    private let movies: Set<String> = ["mov", "mp4", "m4v"]
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("qme-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func touch(_ rel: String) throws {
        let url = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }

    func testScanTypesCaseFoldingIgnoredAndHidden() async throws {
        for n in ["a.mov", "B.MOV", "c.mp4", "d.m4v", "e.wav", "f.wav", "g.txt", "noext", ".hidden.mov", "z.avi"] { try touch(n) }
        try touch("Sub/inner.mov")
        let r = await FolderScan.scan(folders: [root], recursive: false, movieExtensions: movies)
        XCTAssertEqual(r.files.map(\.name).sorted(), ["B.MOV", "a.mov", "c.mp4", "d.m4v", "z.avi"].sorted())
        XCTAssertEqual(Set(r.files.map(\.ext)), ["mov", "mp4", "m4v", "avi"])   // avi: UTType conforms to .movie
        XCTAssertEqual(r.ignoredTotal, 4)
        XCTAssertEqual(r.ignored.first, IgnoredGroup(ext: "wav", count: 2))
        XCTAssertTrue(r.files.allSatisfy { $0.subfolder.isEmpty && $0.size == 1 && $0.modified != nil })
    }

    func testRecursiveScanShowsSubfolderPrefixAndSkipsHiddenAndPackages() async throws {
        try touch("a.mov"); try touch("Cam B/b.mov"); try touch("Cam B/Deep/c.mp4")
        try touch(".secret/h.mov"); try touch("Proj.fcpbundle/inside.mov")
        // ".fcpbundle" is a package type for LaunchServices, so its contents must not be listed.
        let r = await FolderScan.scan(folders: [root], recursive: true, movieExtensions: movies)
        let rel = r.files.map { $0.subfolder + $0.name }
        XCTAssertTrue(rel.contains("a.mov"))
        XCTAssertTrue(rel.contains("Cam B/b.mov"))
        XCTAssertTrue(rel.contains("Cam B/Deep/c.mp4"))
        XCTAssertFalse(rel.contains { $0.contains("h.mov") })
        XCTAssertEqual(rel.first, "a.mov")                                       // top level first
    }

    func testSeveralFoldersPrefixFolderNameAndDedupe() async throws {
        try touch("One/a.mov"); try touch("Two/b.mov"); try touch("Two/Sub/c.mov")
        let one = root.appendingPathComponent("One"), two = root.appendingPathComponent("Two")
        let r = await FolderScan.scan(folders: [one, two, two], recursive: true, movieExtensions: movies)
        XCTAssertEqual(r.files.map { $0.subfolder + $0.name }, ["One/a.mov", "Two/b.mov", "Two/Sub/c.mov"])
    }

    func testScanOf5000StubFilesIsFast() async throws {
        for d in 0..<10 {
            let dir = root.appendingPathComponent("d\(d)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for i in 0..<500 {
                let ext = ["mov", "MOV", "mp4", "m4v", "wav"][i % 5]
                XCTAssertTrue(FileManager.default.createFile(atPath: dir.appendingPathComponent("clip_\(i).\(ext)").path, contents: nil))
            }
        }
        let t0 = ContinuousClock.now
        let r = await FolderScan.scan(folders: [root], recursive: true, movieExtensions: movies)
        let ms = (ContinuousClock.now - t0) / .milliseconds(1)
        print("SCAN5000 files=\(r.files.count) ignored=\(r.ignoredTotal) ms=\(ms)")
        XCTAssertEqual(r.files.count, 4000)
        XCTAssertEqual(r.ignoredTotal, 1000)
        XCTAssertLessThan(ms, 3000)
        var s = ImportSelection(files: r.files)       // selection ops on 4,000 rows stay instant too
        let t1 = ContinuousClock.now
        s.only("mov"); s.filter = "clip_1"; s.selectNoneVisible(); _ = s.types
        XCTAssertLessThan((ContinuousClock.now - t1) / .milliseconds(1), 500)
    }
}

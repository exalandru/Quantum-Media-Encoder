import XCTest
@testable import QMECore

/// The app's `StaleOutput.partPath` mirrors the engine's `.part` name; the same literals are asserted there
/// (Tests/QMEAppTests/R1bTests.swift, `testPartNameMirrorsTheEnginesRule`). If one side changes, one test fails.
final class R1bPartNameTests: XCTestCase {
    func testTheEnginesPartNameIsTheOneTheAppRemovesAtLaunch() {
        XCTAssertEqual(partURL(for: URL(fileURLWithPath: "/a/b/clip – H.264.mp4")).path, "/a/b/clip – H.264.part.mp4")
        XCTAssertEqual(partURL(for: URL(fileURLWithPath: "/a/b/x.y.mov")).path, "/a/b/x.y.part.mov")
    }
}

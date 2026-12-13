import XCTest
@testable import QMECore

/// The decision behind the "Transparency is not kept" line on the job card and in Diagnostics: pure, no media.
final class AlphaPolicyTests: XCTestCase {
    func testTransparencyWarningTable() {
        // (source has alpha, codec, copy video) -> warns
        let table: [(Bool, OutputCodec, Bool, Bool)] = [
            (true, .proRes4444, false, true),
            (true, .proRes4444XQ, false, true),
            (true, .proRes422HQ, false, false),   // never had alpha: the engine's own wording, no card line
            (true, .h264, false, false),
            (true, .hevc, false, false),
            (false, .proRes4444, false, false),
            (false, .proRes4444XQ, false, false),
            (true, .proRes4444, true, false),     // Copy video keeps the stream
            (true, .proRes4444XQ, true, false),
        ]
        for (alpha, codec, copy, expected) in table {
            XCTAssertEqual(AlphaPolicy.warnsTransparencyLost(sourceHasAlpha: alpha, codec: codec, copyVideo: copy), expected,
                           "alpha=\(alpha) \(codec) copy=\(copy)")
        }
    }

    func testEngineWarningTable() {
        XCTAssertEqual(AlphaPolicy.engineWarning(sourceHasAlpha: true, codec: .proRes4444, copyVideo: false),
                       "Transparency is not kept: the output is opaque.")
        XCTAssertEqual(AlphaPolicy.engineWarning(sourceHasAlpha: true, codec: .proRes4444XQ, copyVideo: false),
                       "Transparency is not kept: the output is opaque.")
        XCTAssertTrue(AlphaPolicy.engineWarning(sourceHasAlpha: true, codec: .h264, copyVideo: false)?.contains("alpha channel") == true)
        XCTAssertNil(AlphaPolicy.engineWarning(sourceHasAlpha: false, codec: .proRes4444, copyVideo: false))
        XCTAssertNil(AlphaPolicy.engineWarning(sourceHasAlpha: true, codec: .proRes4444, copyVideo: true))
    }
}

import XCTest
import AVFoundation
import CoreMedia
@testable import QMECore

/// R6: VFR detection must look at the whole presented timeline (single
/// sample-cursor walk), not just the first 32 samples.
final class VFRTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("qme-vfr-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// CFR clip → false.
    func testCFRClipIsNotVFR() async throws {
        let source = url("cfr.mov")
        try await makeTimedClip(at: source, TimedClipSpec.cfr(count: 45, num: 30, den: 1))
        let report = try await Pipeline.probe(source)
        XCTAssertFalse(report.isVFR)
        XCTAssertEqual(report.frameCount, 45)
    }

    /// The 40th frame (index 39) has a double duration — a gap after the first
    /// 32 samples. The old first-32-sample scan reported false; the whole-timeline
    /// walk must report true.
    func testLateGapFrameIsVFR() async throws {
        var pts: [CMTime] = []
        var durations: [CMTime] = []
        var t: Int64 = 0 // timescale 600
        for i in 0..<45 {
            let d: Int64 = i == 39 ? 40 : 20
            pts.append(CMTime(value: t, timescale: 600))
            durations.append(CMTime(value: d, timescale: 600))
            t += d
        }
        let source = url("gap.mov")
        try await makeTimedClip(at: source, TimedClipSpec(pts: pts, durations: durations))
        let report = try await Pipeline.probe(source)
        XCTAssertTrue(report.isVFR, "a double-duration 40th frame must be detected as VFR")
        XCTAssertEqual(report.frameCount, 45)
    }

    /// An edit-list-trimmed CFR clip → false.
    func testEditListTrimmedCFRClipIsNotVFR() async throws {
        var spec = ClipSpec()
        spec.frames = 45
        spec.fps = 30
        let source = url("trimmed.mov")
        try await makeEditListClip(at: source, spec: spec,
                                   segments: [(sourceStart: 0.5, sourceEnd: 1.5, destinationStart: 0.5)])
        let report = try await Pipeline.probe(source)
        XCTAssertFalse(report.isVFR)
        XCTAssertEqual(report.frameCount, 30)
    }
}

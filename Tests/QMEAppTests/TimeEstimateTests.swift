import XCTest
import QMECore
@testable import QMEAppModel

final class TimeEstimateTests: XCTestCase {
    private let hevc = JobSettings(codec: .hevc, container: .mp4)
    private let prores = JobSettings(codec: .proRes422HQ, container: .mov)

    func testSecondsLeftFromMeasuredProgress() throws {
        // 25% in 10 s -> 30 s left.
        XCTAssertEqual(try XCTUnwrap(TimeEstimate.secondsLeft(fraction: 0.25, elapsed: 10)), 30, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(TimeEstimate.secondsLeft(fraction: 1, elapsed: 10)), 0, accuracy: 1e-9)
    }

    func testNothingIsReportedBeforeEnoughProgressIsMeasured() {
        XCTAssertNil(TimeEstimate.secondsLeft(fraction: 0.25, elapsed: 0.4))
        XCTAssertNil(TimeEstimate.secondsLeft(fraction: 0.004, elapsed: 10))
        XCTAssertNil(TimeEstimate.runningRealtime(fraction: 0.5, elapsed: 10, sourceSeconds: 0))
    }

    func testRunningRealtimeIsSourceSecondsPerWallSecond() throws {
        // 50% of a 60 s source in 10 s wall = 3x.
        XCTAssertEqual(try XCTUnwrap(TimeEstimate.runningRealtime(fraction: 0.5, elapsed: 10, sourceSeconds: 60)), 3, accuracy: 1e-9)
    }

    func testWorkSecondsUsesTheTrimmedLength() {
        XCTAssertEqual(TimeEstimate.workSeconds(duration: 60, trim: nil), 60)
        XCTAssertEqual(TimeEstimate.workSeconds(duration: 60, trim: TrimRange(start: 10, end: 25)), 15)
        XCTAssertEqual(TimeEstimate.workSeconds(duration: 60, trim: TrimRange(start: 0, end: 60)), 60)
        XCTAssertNil(TimeEstimate.workSeconds(duration: nil, trim: nil))
        XCTAssertNil(TimeEstimate.workSeconds(duration: 0, trim: nil))
    }

    func testExpectedRealtimeIsTheMedianOfTheSameKindOnly() {
        let k = TimeEstimate.Kind(hevc), other = TimeEstimate.Kind(prores)
        let s = [TimeEstimate.Sample(kind: k, realtime: 1), .init(kind: k, realtime: 9), .init(kind: k, realtime: 3),
                 .init(kind: other, realtime: 100)]
        XCTAssertEqual(TimeEstimate.expectedRealtime(for: k, samples: s), 3)
        XCTAssertEqual(TimeEstimate.expectedRealtime(for: other, samples: s), 100)
        XCTAssertEqual(TimeEstimate.expectedRealtime(for: k, samples: Array(s.prefix(2))), 5)
        XCTAssertNil(TimeEstimate.expectedRealtime(for: TimeEstimate.Kind(JobSettings(codec: .h264, container: .mp4)), samples: s))
    }

    func testCopyVideoIsItsOwnKind() {
        var copy = hevc; copy.copyVideo = true
        XCTAssertNotEqual(TimeEstimate.Kind(copy), TimeEstimate.Kind(hevc))
        var copyProRes = prores; copyProRes.copyVideo = true
        XCTAssertEqual(TimeEstimate.Kind(copy), TimeEstimate.Kind(copyProRes))
    }

    func testWaitingEstimateNeedsASampleAndADuration() throws {
        let s = [TimeEstimate.Sample(kind: TimeEstimate.Kind(hevc), realtime: 2)]
        XCTAssertEqual(try XCTUnwrap(TimeEstimate.waitingSeconds(duration: 60, trim: nil, settings: hevc, samples: s)), 30, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(TimeEstimate.waitingSeconds(duration: 60, trim: TrimRange(start: 0, end: 20), settings: hevc, samples: s)), 10, accuracy: 1e-9)
        XCTAssertNil(TimeEstimate.waitingSeconds(duration: 60, trim: nil, settings: prores, samples: s))
        XCTAssertNil(TimeEstimate.waitingSeconds(duration: nil, trim: nil, settings: hevc, samples: s))
        XCTAssertNil(TimeEstimate.waitingSeconds(duration: 60, trim: nil, settings: hevc, samples: []))
    }

    func testTotalIsNilUnlessEveryJobHasAnEstimate() {
        XCTAssertEqual(TimeEstimate.total([22, 8, 250]), 280)
        XCTAssertNil(TimeEstimate.total([22, nil]))
        XCTAssertNil(TimeEstimate.total([]))
    }

    func testFormatMatchesTheMockup() {
        XCTAssertEqual(TimeEstimate.format(22), "22s")
        XCTAssertEqual(TimeEstimate.format(70), "1m10s")
        XCTAssertEqual(TimeEstimate.format(260), "4m20s")
        XCTAssertEqual(TimeEstimate.format(3900), "1h05m")
        XCTAssertEqual(TimeEstimate.format(-3), "0s")
    }

    func testSummaryLeavesOutWhatIsNotMeasured() {
        XCTAssertEqual(TimeEstimate.summary(running: 1, secondsLeft: 103, waiting: 3, waitingEstimate: 260),
                       "1 running · 1m43s left · 3 waiting · est. 4m20s")
        XCTAssertEqual(TimeEstimate.summary(running: 0, secondsLeft: nil, waiting: 3, waitingEstimate: 260), "3 waiting · est. 4m20s")
        XCTAssertEqual(TimeEstimate.summary(running: 1, secondsLeft: nil, waiting: 2, waitingEstimate: nil), "1 running · 2 waiting")
        XCTAssertNil(TimeEstimate.summary(running: 0, secondsLeft: nil, waiting: 0, waitingEstimate: nil))
    }
}

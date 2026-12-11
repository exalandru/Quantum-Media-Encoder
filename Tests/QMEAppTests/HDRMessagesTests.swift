import XCTest
import QMECore
@testable import QMEAppModel

/// A7: what the card shows for the HDR refusals (the engine's own wording, no second copy of it).
final class HDRMessagesTests: XCTestCase {
    private func report(warnings: [String]) -> ProbeReport {
        ProbeReport(url: "/x.mov", container: "mov", supported: false, duration: 1, videoStart: 0, videoCodec: "hvc1",
                    videoCodecName: "HEVC", width: 64, height: 36, fps: 24, isVFR: false, frameCount: 24,
                    primaries: "ITU_R_2020", transfer: "ITU_R_709_2", matrix: "ITU_R_2020", range: "video",
                    audioFormat: nil, audioChannels: nil, audioSampleRate: nil, audioBitrate: nil, warnings: warnings)
    }

    func testWideGamutSDRRefusalSaysWhatItIsAndNotThatItIsHDR() {
        let text = "SDR source tagged BT.2020 (wide gamut without an HDR transfer) — not supported in this version"
        XCTAssertEqual(Plain.refusal(report(warnings: [text])), text + ". Nothing will be written.")
        XCTAssertFalse(Plain.refusal(report(warnings: [text])).contains("HDR source"))
    }

    func testEngineRefusalsOfHDRReachTheCardUnchanged() {
        let errors: [PipelineError] = [
            .hdrNeedsTenBitOutput(transfer: "PQ", codec: "H.264"), .hdrToSDRUnsupported, .hdrMatrixChangeUnsupported,
            .dolbyVisionBaseLayerUnsupported(profile: 5), .bitDepthUnsupported(codec: "H.264", bitDepth: 10),
        ]
        for e in errors {
            XCTAssertEqual(Plain.convertFailure(e), e.errorDescription)
            XCTAssertFalse((e.errorDescription ?? "").isEmpty)
        }
    }
}

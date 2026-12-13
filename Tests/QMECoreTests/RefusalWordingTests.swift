import XCTest
@testable import QMECore

/// A refusal may only name choices the user can make in this build: the presets (ProRes 422 HQ, ProRes 4444, ProRes 4444 XQ,
/// HEVC, H.264) and the Copy video option. There is no 10-bit HEVC control and no SDR conversion.
final class RefusalWordingTests: XCTestCase {
    private let unavailable = ["HEVC 10-bit", "10-bit HEVC", "convert to SDR", "Convert to SDR", "tone map", "Tone map"]

    func testHDRRefusalMessagesNameOnlyAvailableChoices() {
        var errors: [PipelineError] = []
        for transfer in ["PQ", "HLG"] {
            for codec in ["H.264", "HEVC 8-bit"] { errors.append(.hdrNeedsTenBitOutput(transfer: transfer, codec: codec)) }
        }
        errors += [.hdrToSDRUnsupported, .hdrMatrixChangeUnsupported, .dolbyVisionBaseLayerUnsupported(profile: 5),
                   .bitDepthUnsupported(codec: "H.264", bitDepth: 10)]
        for e in errors {
            // A message may state that something is not supported; it must not OFFER an option that does not exist.
            // The sentences that offer something are the ones that say "choose".
            let text = e.errorDescription ?? ""
            let offers = text.split(separator: ".").filter { $0.lowercased().contains("choose") }.map(String.init)
            for sentence in offers {
                for phrase in unavailable { XCTAssertFalse(sentence.contains(phrase), "“\(phrase)” offered in: \(text)") }
            }
            if case .hdrNeedsTenBitOutput = e { XCTAssertEqual(offers.count, 1, text) }
        }
    }

    func testTheEightBitRefusalPointsAtTheRealChoices() {
        let text = PipelineError.hdrNeedsTenBitOutput(transfer: "PQ", codec: "H.264").errorDescription
        XCTAssertEqual(text, "This file is HDR (PQ). H.264 here is 8-bit and cannot hold it. Choose a ProRes preset or Copy video. Nothing will be written.")
    }
}

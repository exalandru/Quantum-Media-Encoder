import XCTest
import CoreMedia
import CoreVideo
@testable import QMECore

final class RecipeTests: XCTestCase {
    func testCodecMapping() {
        XCTAssertEqual(OutputCodec.proRes422HQ.cmType, kCMVideoCodecType_AppleProRes422HQ)
        XCTAssertEqual(OutputCodec.proRes4444XQ.cmType, kCMVideoCodecType_AppleProRes4444XQ)
        XCTAssertEqual(OutputCodec.h264.cmType, kCMVideoCodecType_H264)
        XCTAssertEqual(OutputCodec.hevc.cmType, kCMVideoCodecType_HEVC)
    }

    func testContainerMapping() {
        XCTAssertEqual(OutputContainer.from("mov"), .mov)
        XCTAssertEqual(OutputContainer.from("mp4"), .mp4)
        XCTAssertEqual(OutputContainer.from("MOV"), .mov)
        XCTAssertEqual(OutputContainer.from("mkv"), nil)
        XCTAssertEqual(OutputContainer.from("webm"), nil)
    }

    func testCodableRoundTrip() throws {
        let recipe = Recipe(
            container: .mov,
            codec: .proRes422HQ,
            audio: .passthrough,
            colorTags: ColorTags(primaries: "ITU_R_709_2", transfer: "ITU_R_709_2", matrix: "ITU_R_709_2"),
            conformFPS: 30
        )
        let data = try JSONEncoder().encode(recipe)
        let back = try JSONDecoder().decode(Recipe.self, from: data)
        XCTAssertEqual(back, recipe)
    }

    func testColorTagsHasAny() {
        XCTAssertFalse(ColorTags().hasAny)
        XCTAssertTrue(ColorTags(primaries: "x").hasAny)
    }
}

final class RecipeContractTests: XCTestCase {
    func testPixelFormatCandidatesFollowTheApprovedMatrix() {
        for codec in [OutputCodec.h264, .hevc] {
            let c = codec.candidatePixelFormats
            XCTAssertEqual(c.map(\.osType), [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange], "\(codec)")
            XCTAssertTrue(c.allSatisfy { $0.chroma == "420" && $0.bitDepth == 8 && $0.range == "video" })
        }
        XCTAssertTrue(OutputCodec.proRes422HQ.candidatePixelFormats.allSatisfy { $0.chroma == "422" && $0.bitDepth == 10 })
        for codec in [OutputCodec.proRes4444, .proRes4444XQ] {
            XCTAssertTrue(codec.candidatePixelFormats.allSatisfy { $0.chroma == "444" }, "\(codec)")
        }
    }

    func testProResIsQuickTimeOnly() {
        for codec in [OutputCodec.proRes422HQ, .proRes4444, .proRes4444XQ] {
            XCTAssertTrue(codec.isAllowed(in: .mov))
            XCTAssertFalse(codec.isAllowed(in: .mp4))
        }
        XCTAssertTrue(OutputCodec.h264.isAllowed(in: .mp4))
        XCTAssertTrue(OutputCodec.hevc.isAllowed(in: .mp4))
    }

    func testAudioModeIsExplicitAndCodable() throws {
        let recipe = Recipe(container: .mp4, codec: .h264, audio: AudioMode.none)
        let back = try JSONDecoder().decode(Recipe.self, from: JSONEncoder().encode(recipe))
        XCTAssertEqual(back.audio, AudioMode.none)
        XCTAssertNotEqual(AudioMode.none, AudioMode.passthrough)
    }

    func testFourCCHelperIsBigEndian() {
        XCTAssertEqual(fourccString(0x61766331), "avc1")
        XCTAssertEqual(fourccString(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), "420v")
        XCTAssertEqual(fourccString(7), "7")
    }
}

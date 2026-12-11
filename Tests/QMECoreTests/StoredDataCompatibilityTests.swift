import XCTest
import AVFoundation
@testable import QMECore

// Stored data written by the code at commit 0d8384f (before any HDR field existed), captured from that tree's
// JSONEncoder output. Every one of these must still decode, and the new optional fields must come back empty.

let recipeJSONFromBeforeHDR = #"""
{
  "audio" : "aac:192000",
  "bitrateMbps" : 8,
  "codec" : "hevc",
  "colorTags" : {
    "matrix" : "ITU_R_709_2",
    "primaries" : "ITU_R_709_2",
    "transfer" : "ITU_R_709_2"
  },
  "conformFPS" : 30,
  "container" : "mp4",
  "copyVideo" : false,
  "crop" : {
    "bottom" : 0,
    "left" : 2,
    "right" : 2,
    "top" : 0
  },
  "fit" : "fill",
  "keyframeIntervalSeconds" : 2,
  "size" : {
    "height" : 720,
    "width" : 1280
  },
  "trim" : {
    "durationTimescale" : 60000,
    "durationValue" : 120000,
    "startTimescale" : 60000,
    "startValue" : 60000
  }
}
"""#

let probeReportJSONFromBeforeHDR = #"""
{
  "assumedColorFields" : [
    "matrix"
  ],
  "audioBitrate" : 128000,
  "audioChannels" : 2,
  "audioFormat" : "aac ",
  "audioSampleRate" : 48000,
  "chromaLocation" : "Left",
  "chromaLocationAssumed" : true,
  "container" : "mov",
  "duration" : 4,
  "fps" : 30,
  "frameCount" : 120,
  "hasAlpha" : false,
  "height" : 1080,
  "isVFR" : false,
  "matrix" : "ITU_R_709_2",
  "primaries" : "ITU_R_709_2",
  "range" : "video",
  "supported" : true,
  "transfer" : "ITU_R_709_2",
  "url" : "\/x\/y.mov",
  "videoCodec" : "hvc1",
  "videoCodecName" : "HEVC",
  "videoStart" : 0,
  "warnings" : [
    "w"
  ],
  "width" : 1920
}
"""#

final class StoredRecipeAndReportCompatibilityTests: XCTestCase {
    func testRecipeWrittenBeforeHDRDecodesAndKeepsEveryValue() throws {
        let recipe = try JSONDecoder().decode(Recipe.self, from: Data(recipeJSONFromBeforeHDR.utf8))
        XCTAssertEqual(recipe.codec, .hevc)
        XCTAssertEqual(recipe.container, .mp4)
        XCTAssertEqual(recipe.audio, .aac(bitrate: 192_000))
        XCTAssertEqual(recipe.colorTags.matrix, "ITU_R_709_2")
        XCTAssertEqual(recipe.conformFPS, 30)
        XCTAssertEqual(recipe.size, OutputSize(width: 1280, height: 720))
        XCTAssertEqual(recipe.fit, .fill)
        XCTAssertEqual(recipe.bitrateMbps, 8)
        XCTAssertEqual(recipe.keyframeIntervalSeconds, 2)
        XCTAssertNil(recipe.bitDepth, "a recipe from before HDR has no bit depth: 8-bit")
    }

    func testProbeReportWrittenBeforeHDRDecodesWithEmptyHDRFields() throws {
        let report = try JSONDecoder().decode(ProbeReport.self, from: Data(probeReportJSONFromBeforeHDR.utf8))
        XCTAssertEqual(report.videoCodec, "hvc1")
        XCTAssertEqual(report.width, 1920)
        XCTAssertTrue(report.supported)
        XCTAssertNil(report.bitDepth)
        XCTAssertNil(report.chromaFormat)
        XCTAssertNil(report.hdrTransfer)
        XCTAssertNil(report.wideGamutSDR)
        XCTAssertNil(report.masteringDisplayColorVolume)
        XCTAssertNil(report.contentLightLevel)
        XCTAssertNil(report.dolbyVision)
    }

    func testRecipeWithABitDepthRoundTrips() throws {
        let recipe = Recipe(container: .mp4, codec: .hevc, bitDepth: 10)
        let back = try JSONDecoder().decode(Recipe.self, from: try JSONEncoder().encode(recipe))
        XCTAssertEqual(back, recipe)
        XCTAssertEqual(back.bitDepth, 10)
    }

    func testNewHDRFieldsRoundTripThroughJSON() throws {
        var report = try JSONDecoder().decode(ProbeReport.self, from: Data(probeReportJSONFromBeforeHDR.utf8))
        report.bitDepth = 10
        report.hdrTransfer = .hlg
        report.masteringDisplayColorVolume = Data([1, 2, 3])
        report.dolbyVision = DolbyVisionConfig(box: "dvvC", profile: 8, level: 1, rpuPresent: true, elPresent: false,
                                                blPresent: true, blCompatibilityID: 4)
        let back = try JSONDecoder().decode(ProbeReport.self, from: try JSONEncoder().encode(report))
        XCTAssertEqual(back.bitDepth, 10)
        XCTAssertEqual(back.hdrTransfer, .hlg)
        XCTAssertEqual(back.masteringDisplayColorVolume, Data([1, 2, 3]))
        XCTAssertEqual(back.dolbyVision, report.dolbyVision)
    }
}

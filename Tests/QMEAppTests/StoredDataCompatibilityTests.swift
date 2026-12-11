import XCTest
import QMECore
@testable import QMEAppModel

// Stored data written by the code at commit 0d8384f (before any HDR field existed), captured from that tree's
// JSONEncoder output: a saved queue and a saved preset library.

let queueJSONFromBeforeHDR = #"""
{
  "jobs" : [
    {
      "audioTranscoded" : false,
      "conformDropped" : 1,
      "conformDuplicated" : 2,
      "destinationPath" : "\/dest",
      "events" : [
        {
          "date" : "2023-11-14T22:13:20Z",
          "message" : "Source a",
          "stage" : "probe"
        }
      ],
      "framesVerified" : 240,
      "id" : "11111111-2222-3333-4444-555555555555",
      "measuredBitrateMbps" : 5.5,
      "outputBytes" : 1234,
      "outputPath" : "\/x\/y – HEVC.mp4",
      "presetBaseline" : {
        "audio" : "passthrough",
        "codec" : "hevc",
        "colorTags" : {

        },
        "container" : "mp4",
        "copyVideo" : false,
        "geometry" : {
          "cropBottom" : 0,
          "cropLeft" : 0,
          "cropRight" : 0,
          "cropTop" : 0,
          "fit" : "fit"
        }
      },
      "presetID" : "hevc",
      "presetName" : "HEVC — Delivery",
      "realtime" : 3.5,
      "settings" : {
        "audio" : "passthrough",
        "bitrateMbps" : 6,
        "codec" : "hevc",
        "colorTags" : {

        },
        "container" : "mp4",
        "copyVideo" : false,
        "geometry" : {
          "cropBottom" : 0,
          "cropLeft" : 0,
          "cropRight" : 0,
          "cropTop" : 0,
          "fit" : "fit",
          "height" : 720,
          "width" : 1280
        }
      },
      "sourcePath" : "\/x\/y.mov",
      "state" : "done",
      "videoCopied" : false
    }
  ],
  "version" : 1
}
"""#

let presetsJSONFromBeforeHDR = #"""
{
  "user" : [
    {
      "accentHex" : 6207743,
      "createdAt" : "2023-11-14T22:13:20Z",
      "id" : "user-1",
      "isBuiltIn" : false,
      "name" : "Mine",
      "settings" : {
        "audio" : "passthrough",
        "bitrateMbps" : 6,
        "codec" : "hevc",
        "colorTags" : {

        },
        "container" : "mp4",
        "copyVideo" : false,
        "geometry" : {
          "cropBottom" : 0,
          "cropLeft" : 0,
          "cropRight" : 0,
          "cropTop" : 0,
          "fit" : "fit",
          "height" : 720,
          "width" : 1280
        }
      },
      "subtitle" : "MP4 · 8-bit 4:2:0 · source size"
    }
  ]
}
"""#

final class StoredQueueAndPresetCompatibilityTests: XCTestCase {
    func testQueueWrittenBeforeHDRDecodesAndKeepsEveryValue() throws {
        let snapshot = try JSONFileStore<QueueSnapshot>.decode(Data(queueJSONFromBeforeHDR.utf8))
        XCTAssertEqual(snapshot.jobs.count, 1)
        let job = snapshot.jobs[0]
        XCTAssertEqual(job.state, .done)
        XCTAssertEqual(job.settings.codec, .hevc)
        XCTAssertEqual(job.settings.bitrateMbps, 6)
        XCTAssertEqual(job.settings.geometry.width, 1280)
        XCTAssertEqual(job.framesVerified, 240)
        XCTAssertEqual(job.events?.first?.message, "Source a")
        XCTAssertNil(job.settings.bitDepth, "settings from before HDR are 8-bit")
        XCTAssertNil(job.presetBaseline.bitDepth)
        XCTAssertNil(job.settings.recipe(sourceWidth: 1920, sourceHeight: 1080).bitDepth,
                     "the recipe built from old settings is the one the old code built")
    }

    func testPresetLibraryWrittenBeforeHDRDecodes() throws {
        let library = try JSONFileStore<PresetLibrary>.decode(Data(presetsJSONFromBeforeHDR.utf8))
        XCTAssertEqual(library.user.count, 1)
        XCTAssertEqual(library.user[0].name, "Mine")
        XCTAssertEqual(library.user[0].settings.codec, .hevc)
        XCTAssertNil(library.user[0].settings.bitDepth)
    }

    func testSettingsWithABitDepthRoundTripAndEightBitOnesWriteNoNewKey() throws {
        var s = JobSettings(codec: .hevc, container: .mp4)
        s.bitDepth = 10
        let back = try JSONDecoder().decode(JobSettings.self, from: try JSONEncoder().encode(s))
        XCTAssertEqual(back.bitDepth, 10)
        XCTAssertEqual(back.recipe(sourceWidth: nil, sourceHeight: nil).bitDepth, 10)
        let plain = try JSONEncoder().encode(JobSettings(codec: .hevc, container: .mp4))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("bitDepth"))
    }
}

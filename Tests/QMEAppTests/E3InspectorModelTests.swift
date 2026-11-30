import XCTest
import QMECore
@testable import QMEAppModel

private func hevc(_ audio: AudioMode = .passthrough) -> JobSettings {
    JobSettings(codec: .hevc, container: .mp4, audio: audio)
}

private func src(duration: Double = 31.428, fps: Double? = 30, channels: Int? = 2, audio: String? = "aac ") -> SourceFacts {
    SourceFacts(duration: duration, fps: fps, isVFR: true, audioChannels: channels, audioFormat: audio)
}

final class E3SettingsCodableTests: XCTestCase {
    /// A queue.json exactly as the code BEFORE E3 wrote it (no conformFPS / copyVideo / trim / result facts).
    private let legacyQueue = """
    {"jobs":[{"id":"6F1E6A5E-0000-4000-8000-000000000001","sourcePath":"/src/a.mov","presetID":"hevc",
    "presetName":"HEVC — Delivery","state":"done","framesVerified":240,"outputPath":"/src/a – HEVC.mp4",
    "presetBaseline":{"codec":"hevc","container":"mp4","audio":"passthrough","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}},
    "settings":{"codec":"hevc","container":"mp4","audio":"none","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}}}],"version":1}
    """

    func testLegacyQueueJSONStillDecodesWithDefaults() throws {
        let snap = try JSONFileStore<QueueSnapshot>.decode(Data(legacyQueue.utf8))
        let job = snap.jobs[0]
        XCTAssertNil(job.settings.conformFPS)
        XCTAssertFalse(job.settings.copyVideo)
        XCTAssertEqual(job.settings.audio, AudioMode.none)
        XCTAssertNil(job.trim)
        XCTAssertNil(job.conformDropped)
        XCTAssertNil(job.videoCopied)
    }

    func testLegacyPresetSettingsDecodeWithDefaults() throws {
        let json = #"{"codec":"proRes422HQ","container":"mov"}"#
        let s = try JSONDecoder().decode(JobSettings.self, from: Data(json.utf8))
        XCTAssertNil(s.conformFPS)
        XCTAssertFalse(s.copyVideo)
        XCTAssertEqual(s.audio, .passthrough)
    }

    func testE3FieldsRoundTripAndTrimLivesOnTheJob() throws {
        var s = hevc(.aac(bitrate: 256_000))
        s.conformFPS = 29.97
        let job = StoredJob(id: UUID(), sourcePath: "/x.mov", presetID: "hevc", presetName: "HEVC", presetBaseline: hevc(),
                            settings: s, state: .done, framesVerified: 120, trim: TrimRange(start: 2.5, end: 6.5),
                            conformDropped: 7, conformDuplicated: 1, videoCopied: false, audioTranscoded: true)
        let back = try JSONFileStore<QueueSnapshot>.decode(JSONFileStore<QueueSnapshot>.encode(QueueSnapshot(jobs: [job])))
        XCTAssertEqual(back.jobs, [job])
        // The trim is not a setting: the encoded settings carry no trim key.
        let settingsJSON = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        XCTAssertFalse(settingsJSON.contains("trim"))
        XCTAssertTrue(settingsJSON.contains("aac:256000"))
    }
}

final class E3RecipeTests: XCTestCase {
    func testRecipeCarriesTrimConformAndAAC() {
        var s = hevc(.aac(bitrate: 256_000))
        s.conformFPS = 30
        let r = s.recipe(sourceWidth: 3840, sourceHeight: 2160, trim: TrimRange(start: 2.5, end: 6.5), sourceDuration: 31.428)
        XCTAssertEqual(r.conformFPS, 30)
        XCTAssertEqual(r.audio, .aac(bitrate: 256_000))
        XCTAssertEqual(r.trim?.start.seconds ?? -1, 2.5, accuracy: 1e-9)
        XCTAssertEqual(r.trim?.duration.seconds ?? -1, 4.0, accuracy: 1e-9)
        XCTAssertFalse(r.copyVideo)
    }

    func testWholeFileTrimSendsNoTrim() {
        let r = hevc().recipe(sourceWidth: 1920, sourceHeight: 1080, trim: TrimRange(start: 0, end: 31.428), sourceDuration: 31.428)
        XCTAssertNil(r.trim)
    }

    func testNTSCRatesMapToTheEngineRationals() {
        for (label, value) in FrameRates.all {
            XCTAssertNotNil(ConformRate(fps: value), "\(label) must be accepted by the engine")
        }
        XCTAssertEqual(ConformRate(fps: 29.97)?.num, 30_000)
        XCTAssertEqual(ConformRate(fps: 29.97)?.den, 1_001)
        XCTAssertEqual(ConformRate(fps: 23.976)?.num, 24_000)
        XCTAssertEqual(ConformRate(fps: 59.94)?.den, 1_001)
        XCTAssertEqual(FrameRates.all.count, ConformRate.supported.count)
    }

    func testCopyVideoRecipeDropsEverythingTheEngineWouldRefuse() {
        var s = hevc()
        s.copyVideo = true
        s.conformFPS = 25
        s.geometry = GeometrySettings(width: 1280, height: 720, cropLeft: 2)
        s.colorTags = ColorTags(primaries: "x")
        let r = s.recipe(sourceWidth: 3840, sourceHeight: 2160, trim: TrimRange(start: 1, end: 3), sourceDuration: 30)
        XCTAssertTrue(r.copyVideo)
        XCTAssertNil(r.conformFPS)
        XCTAssertNil(r.crop)
        XCTAssertNil(r.size)
        XCTAssertFalse(r.colorTags.hasAny)
        XCTAssertNotNil(r.trim)
    }
}

final class E3FrameGridTests: XCTestCase {
    func testSnapsToTheNominalFrameGridAndClamps() {
        XCTAssertEqual(FrameGrid.snap(2.51, fps: 30, duration: 31.428), 2.5, accuracy: 1e-9)
        XCTAssertEqual(FrameGrid.snap(2.52, fps: 30, duration: 31.428), 2.5333333, accuracy: 1e-6)
        XCTAssertEqual(FrameGrid.snap(-1, fps: 30, duration: 10), 0)
        // 31.428 s is not a grid point (943/30 = 31.4333): Out is clamped to the duration.
        XCTAssertEqual(FrameGrid.snap(31.43, fps: 30, duration: 31.428), 31.428, accuracy: 1e-9)
        XCTAssertEqual(FrameGrid.snap(1.01, fps: nil, duration: 10), 1.0, accuracy: 1e-9)
    }

    func testProbedAverageRateSnapsToTheStandardGrid() {
        // IMG_0777 probes as 29.9968 fps: 6.5 s must stay 6.500, not 6.5003.
        XCTAssertEqual(FrameGrid.gridRate(29.996822), 30)
        XCTAssertEqual(FrameGrid.gridRate(29.97), 30_000.0 / 1001, accuracy: 1e-9)
        XCTAssertEqual(FrameGrid.gridRate(29.994951), 30)
        XCTAssertEqual(FrameGrid.gridRate(nil), 30)
        XCTAssertEqual(FrameGrid.gridRate(12.5), 12.5)
        XCTAssertEqual(FrameGrid.snapTyped(6.5, fps: 29.996822, duration: 31.428), 6.5, accuracy: 1e-12)
        XCTAssertEqual(FrameGrid.frameCount(start: 2.5, end: 6.5, fps: 29.996822), 120)
    }

    func testWithinHalfAFrameOfTheEndIsTheEnd() {
        // IMG_0784: duration 9.868333, grid 296/30 = 9.8667. Typing the shown 00:09.868 must not create a trim.
        XCTAssertEqual(FrameGrid.snap(9.868, fps: 29.994951, duration: 9.868333), 9.868333, accuracy: 1e-9)
        XCTAssertEqual(FrameGrid.snapTyped(9.868, fps: 29.994951, duration: 9.868333), 9.868333, accuracy: 1e-9)
        XCTAssertEqual(FrameGrid.snap(9.8, fps: 29.994951, duration: 9.868333), 9.8, accuracy: 1e-9)
    }

    func testTypedOutPastTheEndIsKeptSoTheErrorCanShow() {
        XCTAssertEqual(FrameGrid.snapTyped(35, fps: 30, duration: 31.428), 35, accuracy: 1e-9)
        XCTAssertEqual(FrameGrid.snapTyped(31.428, fps: 30, duration: 31.428), 31.428, accuracy: 1e-9)
        XCTAssertEqual(FrameGrid.snapTyped(2.51, fps: 30, duration: 31.428), 2.5, accuracy: 1e-9)
    }

    func testFrameCountHint() {
        XCTAssertEqual(FrameGrid.frameCount(start: 2.5, end: 6.5, fps: 30), 120)
        XCTAssertEqual(FrameGrid.frameCount(start: 0, end: 30.503, fps: 30), 915)
        XCTAssertEqual(FrameGrid.frameCount(start: 3, end: 3, fps: 30), 0)
    }

    func testFormatAndParse() {
        XCTAssertEqual(FrameGrid.format(2.5), "00:02.500")
        XCTAssertEqual(FrameGrid.format(31.428), "00:31.428")
        XCTAssertEqual(FrameGrid.format(3725.25), "1:02:05.250")
        XCTAssertEqual(FrameGrid.parse("00:02.500"), 2.5)
        XCTAssertEqual(FrameGrid.parse("2,5"), 2.5)
        XCTAssertEqual(FrameGrid.parse("1:02:05.25"), 3725.25)
        XCTAssertEqual(FrameGrid.parse("90"), 90)
        XCTAssertNil(FrameGrid.parse(""))
        XCTAssertNil(FrameGrid.parse("abc"))
        XCTAssertNil(FrameGrid.parse("1.5:20"))
        XCTAssertNil(FrameGrid.parse("-3"))
        XCTAssertNil(FrameGrid.parse("1:2:3:4"))
    }
}

final class E3ValidationTests: XCTestCase {
    func testValidTrimHasNoIssue() {
        XCTAssertEqual(JobValidation.issues(settings: hevc(.aac(bitrate: 256_000)), trim: TrimRange(start: 2.5, end: 6.5), source: src()), [])
        XCTAssertEqual(JobValidation.issues(settings: hevc(), trim: nil, source: src()), [])
    }

    func testOutPastTheEnd() {
        let i = JobValidation.issues(settings: hevc(.none), trim: TrimRange(start: 2.5, end: 35), source: src())
        XCTAssertEqual(i, [.trimOutPastEnd(duration: 31.428)])
        XCTAssertTrue(i[0].isTrim)
        XCTAssertTrue(i[0].message.contains("00:31.428"))
    }

    func testOutExactlyAtTheEndIsFine() {
        XCTAssertEqual(JobValidation.issues(settings: hevc(.none), trim: TrimRange(start: 1, end: 31.428), source: src()), [])
    }

    func testInNotBeforeOut() {
        XCTAssertEqual(JobValidation.issues(settings: hevc(.none), trim: TrimRange(start: 5, end: 5), source: src()), [.trimNotBeforeOut])
        XCTAssertEqual(JobValidation.issues(settings: hevc(.none), trim: TrimRange(start: 6, end: 5), source: src()), [.trimNotBeforeOut])
    }

    func testNegativeIn() {
        XCTAssertEqual(JobValidation.issues(settings: hevc(.none), trim: TrimRange(start: -1, end: 5), source: src()), [.trimStartNegative])
    }

    func testAACWithMoreThanEightChannels() {
        let i = JobValidation.issues(settings: hevc(.aac(bitrate: 192_000)), trim: nil, source: src(channels: 12, audio: "lpcm"))
        XCTAssertEqual(i, [.aacTooManyChannels(12)])
        XCTAssertEqual(JobValidation.issues(settings: hevc(.aac(bitrate: 192_000)), trim: nil, source: src(channels: 8)), [])
        XCTAssertEqual(JobValidation.issues(settings: hevc(.passthrough), trim: nil, source: src(channels: 12, audio: "lpcm")), [])
    }

    func testCopyVideoConflicts() {
        var s = hevc(.aac(bitrate: 128_000))
        s.copyVideo = true
        s.conformFPS = 30
        s.geometry = GeometrySettings(width: 1280, height: 720)
        s.colorTags = ColorTags(primaries: "p")
        let i = JobValidation.issues(settings: s, trim: nil, source: src())
        XCTAssertEqual(i, [.copyWithAAC, .copyWithGeometry, .copyWithColour, .copyWithConform])
        s.audio = .passthrough; s.conformFPS = nil; s.geometry = GeometrySettings(); s.colorTags = ColorTags()
        XCTAssertEqual(JobValidation.issues(settings: s, trim: nil, source: src()), [])
    }

    func testTrimmedAudioCopyIsNotBlockedInTheUI() {
        // The engine decides (it verifies the cut audio afterwards and measured fine on a real AAC source).
        XCTAssertEqual(JobValidation.issues(settings: hevc(.passthrough), trim: TrimRange(start: 1, end: 3), source: src()), [])
        XCTAssertEqual(JobValidation.issues(settings: hevc(.passthrough), trim: TrimRange(start: 1, end: 3), source: src(audio: "lpcm")), [])
    }

    func testUnsupportedFrameRate() {
        var s = hevc(.none)
        s.conformFPS = 29
        XCTAssertEqual(JobValidation.issues(settings: s, trim: nil, source: src()), [.conformRateUnsupported(29)])
        s.conformFPS = 29.97
        XCTAssertEqual(JobValidation.issues(settings: s, trim: nil, source: src()), [])
    }

    func testNoSourceYetOnlyChecksWhatIsKnown() {
        XCTAssertEqual(JobValidation.issues(settings: hevc(), trim: TrimRange(start: 5, end: 2), source: nil), [.trimNotBeforeOut])
        XCTAssertEqual(JobValidation.issues(settings: hevc(), trim: nil, source: nil), [])
    }
}

final class E3CardFactsTests: XCTestCase {
    func testWaitingTagsSingleExample() {
        var s = hevc(.aac(bitrate: 256_000))
        s.conformFPS = 30
        XCTAssertEqual(CardFacts.waitingTags(settings: s, trim: TrimRange(start: 2.5, end: 6.5), duration: 31.428),
                       ["trim 00:02.500 → 00:06.500", "30 fps constant", "AAC 256k"])
    }

    func testWaitingTagsCopy() {
        var s = hevc()
        s.copyVideo = true
        XCTAssertEqual(CardFacts.waitingTags(settings: s, trim: nil, duration: 30.5), ["no re-encode", "audio copy"])
    }

    func testWaitingTagsNTSCLabelAndNoAudio() {
        var s = hevc(.none)
        s.conformFPS = 29.97
        XCTAssertEqual(CardFacts.waitingTags(settings: s, trim: TrimRange(start: 0, end: 31.428), duration: 31.428),
                       ["29.97 fps constant", "no audio"])
    }

    func testFinishedConformTags() {
        var s = hevc(.aac(bitrate: 192_000))
        s.conformFPS = 25
        XCTAssertEqual(CardFacts.finishedTags(settings: s, written: 247, dropped: 49, duplicated: 0, videoCopied: false),
                       ["296 → 247 frames", "25 fps constant", "49 skipped · 0 held", "AAC 192k"])
    }

    func testFinishedConformWithHeldFrames() {
        var s = hevc(.none)
        s.conformFPS = 30
        XCTAssertEqual(CardFacts.finishedTags(settings: s, written: 100, dropped: 0, duplicated: 3, videoCopied: false).first, "97 → 100 frames")
    }

    func testFinishedCopyAndPlain() {
        var c = hevc()
        c.copyVideo = true
        XCTAssertEqual(CardFacts.finishedTags(settings: c, written: 915, dropped: nil, duplicated: nil, videoCopied: true), ["915 / 915 frames identical"])
        XCTAssertEqual(CardFacts.finishedTags(settings: hevc(), written: 240, dropped: nil, duplicated: nil, videoCopied: false), ["240/240 frames verified"])
    }

    func testSectionSummaries() {
        var s = hevc()
        s.conformFPS = 30
        XCTAssertEqual(CardFacts.trimSectionSummary(settings: s, trim: TrimRange(start: 2.5, end: 6.5), duration: 31.4, multi: false, invalid: false), "4.000 s · 30 fps")
        XCTAssertEqual(CardFacts.trimSectionSummary(settings: hevc(), trim: nil, duration: 31.4, multi: false, invalid: false), "whole file")
        XCTAssertEqual(CardFacts.trimSectionSummary(settings: s, trim: nil, duration: 31.4, multi: true, invalid: false), "per file · 30 fps")
        XCTAssertEqual(CardFacts.trimSectionSummary(settings: s, trim: nil, duration: 31.4, multi: false, invalid: true), "trim invalid")
    }

    func testAudioSummary() {
        XCTAssertEqual(CardFacts.audioSummary(.aac(bitrate: 256_000), source: src(), sampleRate: 48_000), "AAC 256k · 48 kHz stereo")
        XCTAssertEqual(CardFacts.audioSummary(.aac(bitrate: 256_000), source: src(), sampleRate: 96_000), "AAC 256k · 48 kHz stereo")
        XCTAssertEqual(CardFacts.audioSummary(.passthrough, source: src(), sampleRate: 48_000), "copy")
        XCTAssertEqual(CardFacts.audioSummary(.none, source: nil, sampleRate: nil), "none")
        XCTAssertEqual(CardFacts.layout(channels: 6, sampleRate: 44_100, forAAC: true), "44.1 kHz 5.1")
    }
}

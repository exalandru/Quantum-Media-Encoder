import XCTest
import QMECore
@testable import QMEAppModel

private func avc(_ codec: OutputCodec = .h264, bitrate: Double? = nil, keyframe: Double? = nil,
                 geometry: GeometrySettings = GeometrySettings(), conform: Double? = nil) -> JobSettings {
    JobSettings(codec: codec, container: codec.isProRes ? .mov : .mp4, geometry: geometry, conformFPS: conform,
                bitrateMbps: bitrate, keyframeIntervalSeconds: keyframe)
}

private func report(height: Int, width: Int = 1920, assumed: [String] = ["primaries", "transfer", "matrix"],
                    range: String = "video", fps: Double? = 25) -> ProbeReport {
    ProbeReport(url: "/x.mov", container: "mov", supported: true, duration: 10, videoStart: 0, videoCodec: "avc1",
                videoCodecName: "H.264", width: width, height: height, fps: fps, isVFR: false, frameCount: 250,
                primaries: nil, transfer: nil, matrix: nil, range: range, audioFormat: nil, audioChannels: nil,
                audioSampleRate: nil, audioBitrate: nil, warnings: [], assumedColorFields: assumed)
}

private func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("qme-r1b-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

private func event(_ stage: PipelineEvent.Stage, _ message: String, at t: Double = 0) -> PipelineEvent {
    PipelineEvent(date: Date(timeIntervalSince1970: 1_700_000_000 + t), stage: stage, message: message)
}

// MARK: - 1. Rate control

final class R1bRateControlTests: XCTestCase {
    func testOldSettingsAndPresetsWithoutRateKeysDecodeUnchanged() throws {
        let json = #"{"codec":"hevc","container":"mp4","audio":"none","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}}"#
        let s = try JSONDecoder().decode(JobSettings.self, from: Data(json.utf8))
        XCTAssertNil(s.bitrateMbps)
        XCTAssertNil(s.keyframeIntervalSeconds)
        XCTAssertEqual(s.codec, .hevc)
        let presets = #"{"user":[{"id":"user-1","name":"Mine","subtitle":"MP4 · 8-bit 4:2:0 · source size","accentHex":6008063,"isBuiltIn":false,"settings":"# + json + #"}]}"#
        let lib = try JSONFileStore<PresetLibrary>.decode(Data(presets.utf8))
        XCTAssertEqual(lib.user[0].settings, s)
    }

    func testOldQueueJSONWithoutRateKeysOrEventsDecodes() throws {
        let legacy = #"{"jobs":[{"id":"6F1E6A5E-0000-4000-8000-000000000001","sourcePath":"/src/a.mov","presetID":"hevc","presetName":"HEVC — Delivery","state":"done","framesVerified":240,"outputPath":"/src/a – HEVC.mp4","presetBaseline":{"codec":"hevc","container":"mp4","audio":"passthrough","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}},"settings":{"codec":"hevc","container":"mp4","audio":"none","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}}}],"version":1}"#
        let snap = try JSONFileStore<QueueSnapshot>.decode(Data(legacy.utf8))
        XCTAssertNil(snap.jobs[0].settings.bitrateMbps)
        XCTAssertNil(snap.jobs[0].events)
        XCTAssertNil(snap.jobs[0].measuredBitrateMbps)
    }

    func testRateValuesRoundTripAndReachTheRecipe() throws {
        let s = avc(.hevc, bitrate: 12, keyframe: 0.5)
        let back = try JSONDecoder().decode(JobSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        let r = s.recipe(sourceWidth: 1920, sourceHeight: 1080)
        XCTAssertEqual(r.bitrateMbps, 12)
        XCTAssertEqual(r.keyframeIntervalSeconds, 0.5)
        XCTAssertNil(avc().recipe(sourceWidth: 1920, sourceHeight: 1080).bitrateMbps, "auto stays nil")
    }

    func testCopyVideoSendsNoRateControl() {
        var s = avc(bitrate: 12); s.copyVideo = true
        let r = s.recipe(sourceWidth: 1920, sourceHeight: 1080)
        XCTAssertNil(r.bitrateMbps)
        XCTAssertNil(r.keyframeIntervalSeconds)
    }

    func testPlaceholderIsTheEnginesAutoValueForTheOutputSizeAndRate() {
        // 1080p25 H.264 → 10.5 (engine's own example); HEVC is half of it.
        XCTAssertEqual(RateFields.bitratePlaceholder(settings: avc(), sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 25), "auto · 10.5")
        XCTAssertEqual(RateFields.bitratePlaceholder(settings: avc(.hevc), sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 25), "auto · 5")
    }

    func testPlaceholderFollowsGeometryAndConformRate() {
        let g = GeometrySettings(width: 1280, height: 720)
        let engine = RateControl.autoBitrateMbps(codec: .h264, width: 1280, height: 720, fps: 30_000.0 / 1001)!
        let shown = RateFields.bitratePlaceholder(settings: avc(geometry: g, conform: 29.97), sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 25)
        XCTAssertEqual(shown, "auto · " + RateFields.text(engine))
        let crop = GeometrySettings(cropLeft: 960)
        XCTAssertEqual(RateFields.autoBitrate(settings: avc(geometry: crop), sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 25),
                       RateControl.autoBitrateMbps(codec: .h264, width: 960, height: 1080, fps: 25))
    }

    func testPlaceholderWithoutProbeProResAndCopy() {
        XCTAssertEqual(RateFields.bitratePlaceholder(settings: avc(), sourceWidth: nil, sourceHeight: nil, sourceFPS: nil), "auto")
        XCTAssertEqual(RateFields.bitratePlaceholder(settings: avc(.proRes422HQ), sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 25), "auto")
        var copy = avc(); copy.copyVideo = true
        XCTAssertNil(RateFields.autoBitrate(settings: copy, sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 25))
        XCTAssertEqual(RateFields.keyframePlaceholder, "auto · 2")
    }

    func testFieldTextParsing() {
        XCTAssertEqual(RateFields.parse(""), .auto)
        XCTAssertEqual(RateFields.parse("  "), .auto)
        XCTAssertEqual(RateFields.parse("12"), .value(12))
        XCTAssertEqual(RateFields.parse("10,5"), .value(10.5))
        XCTAssertEqual(RateFields.parse("10."), .value(10))
        XCTAssertEqual(RateFields.parse("abc"), .invalid)
        XCTAssertEqual(RateFields.parse("1e3"), .invalid)
        XCTAssertEqual(RateFields.parse("inf"), .invalid)
        XCTAssertEqual(RateFields.text(12), "12")
        XCTAssertEqual(RateFields.text(10.5), "10.5")
        XCTAssertEqual(RateFields.text(nil), "")
    }

    func testOutOfRangeIsRefusedLikeOtherFields() {
        func issues(_ s: JobSettings) -> [JobIssue] { JobValidation.issues(settings: s, trim: nil, source: nil) }
        XCTAssertEqual(issues(avc(bitrate: 12, keyframe: 2)), [])
        XCTAssertEqual(issues(avc(bitrate: 0.1)), [.bitrateOutOfRange(0.1)])
        XCTAssertEqual(issues(avc(bitrate: 5000)), [.bitrateOutOfRange(5000)])
        XCTAssertEqual(issues(avc(keyframe: 0)), [.keyframeOutOfRange(0)])
        XCTAssertEqual(issues(avc(keyframe: 600)), [.keyframeOutOfRange(600)])
        XCTAssertEqual(issues(avc(.proRes422HQ, bitrate: 10)), [.proResWithRateControl])
        var copy = avc(keyframe: 1); copy.copyVideo = true
        XCTAssertEqual(issues(copy), [.copyWithRateControl])
        // Every issue is one the engine would refuse, and says so without raw numbers.
        for i in issues(avc(bitrate: 0.1)) + issues(avc(keyframe: 600)) {
            XCTAssertTrue(i.isRate)
            XCTAssertFalse(i.message.contains("0.10000000000000001"))
        }
        XCTAssertEqual(JobIssue.bitrateOutOfRange(0.1).message, "Bitrate 0.1 Mb/s is outside 0.5–800 Mb/s. Clear the field for auto.")
    }

    func testEngineRefusesWhatTheValidationReportsAndAcceptsWhatItAllows() {
        for s in [avc(bitrate: 0.1), avc(keyframe: 600), avc(.proRes422HQ, bitrate: 10)] {
            XCTAssertFalse(JobValidation.issues(settings: s, trim: nil, source: nil).isEmpty)
            XCTAssertThrowsError(try RateControl.validate(s.recipe(sourceWidth: 1920, sourceHeight: 1080)))
        }
        let ok = avc(bitrate: 12, keyframe: 1)
        XCTAssertNoThrow(try RateControl.validate(ok.recipe(sourceWidth: 1920, sourceHeight: 1080)))
    }

    func testWaitingAndDoneCardTags() {
        XCTAssertTrue(CardFacts.waitingTags(settings: avc(bitrate: 12), trim: nil, duration: 10).contains("12 Mb/s"))
        XCTAssertTrue(CardFacts.waitingTags(settings: avc(keyframe: 1), trim: nil, duration: 10).contains("keyframe every 1 s"))
        XCTAssertFalse(CardFacts.waitingTags(settings: avc(), trim: nil, duration: 10).contains { $0.contains("Mb/s") }, "auto shows no tag")
        XCTAssertFalse(CardFacts.waitingTags(settings: avc(.proRes422HQ, bitrate: 12), trim: nil, duration: 10).contains("12 Mb/s"))
        let done = CardFacts.finishedTags(settings: avc(), written: 250, dropped: nil, duplicated: nil, videoCopied: false,
                                          measuredBitrateMbps: 10.66)
        XCTAssertEqual(done.last, "10.66 Mb/s")
        let prores = CardFacts.finishedTags(settings: avc(.proRes422HQ), written: 250, dropped: nil, duplicated: nil, videoCopied: false,
                                            measuredBitrateMbps: 900)
        XCTAssertFalse(prores.contains { $0.contains("Mb/s") })
        let copied = CardFacts.finishedTags(settings: avc(), written: 250, dropped: nil, duplicated: nil, videoCopied: true,
                                            measuredBitrateMbps: 10)
        XCTAssertFalse(copied.contains { $0.contains("Mb/s") })
    }

    func testSavedPresetCarriesTheValuesAndItsSubtitleMentionsTheBitrate() {
        var lib = PresetLibrary()
        let p = lib.add(name: "Web 12", settings: avc(bitrate: 12))!
        XCTAssertEqual(p.settings.bitrateMbps, 12)
        XCTAssertEqual(p.subtitle, "MP4 · 8-bit 4:2:0 · source size · 12 Mb/s")
        XCTAssertEqual(Preset.subtitle(for: avc()), "MP4 · 8-bit 4:2:0 · source size")
    }
}

// MARK: - 2. Assumed colour

final class R1bAssumedColorTests: XCTestCase {
    func testTheTagFollowsWhatTheProbeAssumed() {
        XCTAssertEqual(AssumedColorText.tag(report: report(height: 480, width: 854), declared: ColorTags()), "assumed BT.601")
        XCTAssertEqual(AssumedColorText.tag(report: report(height: 576, width: 720), declared: ColorTags()), "assumed BT.601")
        XCTAssertEqual(AssumedColorText.tag(report: report(height: 720), declared: ColorTags()), "assumed BT.709")
        XCTAssertEqual(AssumedColorText.tag(report: report(height: 1080), declared: ColorTags()), "assumed BT.709")
        XCTAssertNil(AssumedColorText.tag(report: report(height: 480, assumed: []), declared: ColorTags()), "a tagged source assumes nothing")
        XCTAssertNil(AssumedColorText.tag(report: nil, declared: ColorTags()))
    }

    func testInspectorSummaryNamesTheStandardAndRange() {
        XCTAssertEqual(AssumedColorText.summary(report: report(height: 480), declared: ColorTags()), "assumed bt601 · tv")
        XCTAssertEqual(AssumedColorText.summary(report: report(height: 1080, range: "full"), declared: ColorTags()), "assumed bt709 · pc")
    }

    func testDeclaredFieldsAreNotAssumed() {
        let all = ColorTags(primaries: "ITU_R_709_2", transfer: "ITU_R_709_2", matrix: "ITU_R_709_2")
        XCTAssertNil(AssumedColorText.tag(report: report(height: 480), declared: all))
        let one = ColorTags(primaries: "ITU_R_709_2")
        XCTAssertEqual(AssumedColorText.fields(report: report(height: 480), declared: one), ["transfer", "matrix"])
        XCTAssertEqual(AssumedColorText.tag(report: report(height: 480), declared: one), "assumed BT.601")
    }

    func testAssumedPrimariesComeFromTheProbeValues() {
        XCTAssertEqual(AssumedColorText.assumedPrimaries(report: report(height: 1080), declared: ColorTags()), "ITU_R_709_2")
        XCTAssertEqual(AssumedColorText.assumedPrimaries(report: report(height: 480), declared: ColorTags()), "SMPTE_C")
        XCTAssertEqual(AssumedColorText.assumedPrimaries(report: report(height: 576), declared: ColorTags()), "EBU_3213")
        XCTAssertNil(AssumedColorText.assumedPrimaries(report: report(height: 480), declared: ColorTags(primaries: "ITU_R_709_2")))
    }
}

// MARK: - 3. Diagnostics

final class R1bDiagnosticsTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let failedRun = [
        event(.probe, "Probed 1920x1080 25 fps", at: 0),
        event(.plan, "Recipe H.264 MP4", at: 1),
        event(.filter, "Chain: none", at: 2),
        event(.write, "Writer opened", at: 3),
        event(.encode, "Encoding", at: 4),
        event(.encode, "Failed: The destination volume is full.", at: 5),
        event(.encode, "The .part file was removed; nothing is left at the destination.", at: 6),
    ]

    func testEventsAreBoundedToTheNewest() {
        let many = (0..<500).map { event(.encode, "e\($0)", at: Double($0)) }
        let kept = Diagnostics.bounded(many)
        XCTAssertEqual(kept.count, Diagnostics.eventCap)
        XCTAssertEqual(kept.first?.message, "e300")
        XCTAssertEqual(kept.last?.message, "e499")
        XCTAssertEqual(Diagnostics.bounded(Array(many.prefix(3))).count, 3)
    }

    func testEventsPersistWithTheJobAndOldQueuesStillDecode() throws {
        let s = avc()
        let job = StoredJob(id: UUID(), sourcePath: "/x.mov", presetID: "h264", presetName: "H.264", presetBaseline: s, settings: s,
                            state: .failed, reason: "Disk full", events: failedRun)
        let data = try JSONFileStore<QueueSnapshot>.encode(QueueSnapshot(jobs: [job]))
        let back = try JSONFileStore<QueueSnapshot>.decode(data)
        XCTAssertEqual(back.jobs[0].events, failedRun)
    }

    func testAJobThatNeverFinishedKeepsNoEventsAfterRestore() {
        let s = avc()
        let job = StoredJob(id: UUID(), sourcePath: "/x.mov", presetID: "h264", presetName: "H.264", presetBaseline: s, settings: s,
                            state: .running, outputPath: "/o.mp4", events: failedRun)
        let done = StoredJob(id: UUID(), sourcePath: "/y.mov", presetID: "h264", presetName: "H.264", presetBaseline: s, settings: s,
                             state: .done, events: failedRun)
        let r = QueueRestore.restore(QueueSnapshot(jobs: [job, done]), sourceExists: { _ in true })
        XCTAssertNil(r[0].job.events)
        XCTAssertEqual(r[1].job.events, failedRun)
    }

    func testStripOfAFailedJob() {
        let strip = Diagnostics.strip(events: failedRun, state: .failed)
        XCTAssertEqual(strip.map(\.stage), [.probe, .plan, .filter, .write, .encode, .read, .verify, .publish])
        XCTAssertEqual(strip.map(\.state), [.passed, .passed, .passed, .passed, .failed, .notReached, .notReached, .notReached])
        XCTAssertEqual(strip[4].text, "encode ✕")
        XCTAssertEqual(strip[0].text, "probe ✓")
        XCTAssertEqual(strip[5].text, "read not reached")
    }

    func testAFailureAtWriteClosesTheStripEvenIfTheEncoderAlreadyLogged() {
        let run = [event(.probe, "a"), event(.plan, "b"), event(.write, "Opened x.part"), event(.encode, "ProRes 422 HQ"),
                   event(.write, "Failed: The destination folder is not writable."), event(.write, "The .part file was removed.")]
        let strip = Diagnostics.strip(events: run, state: .failed)
        XCTAssertEqual(strip.map(\.stage), [.probe, .plan, .encode, .write, .filter, .read, .verify, .publish])
        XCTAssertEqual(strip.map(\.state), [.passed, .passed, .passed, .failed, .notReached, .notReached, .notReached, .notReached])
    }

    func testStripOfADoneJobMarksUnusedStagesAsSuch() {
        let ok = [event(.probe, "a"), event(.plan, "b"), event(.write, "c"), event(.encode, "d"), event(.read, "e"),
                  event(.verify, "f"), event(.publish, "g")]
        let strip = Diagnostics.strip(events: ok, state: .done)
        XCTAssertFalse(strip.contains { $0.state == .failed || $0.state == .notReached })
        XCTAssertEqual(strip.first { $0.stage == .filter }?.state, .notUsed)
    }

    func testStatusParts() {
        XCTAssertEqual(Diagnostics.statusParts(state: .failed, reason: "The destination volume is full.", events: failedRun, timeZone: utc),
                       ["failed · The destination volume is full.", "stage: encode", "22:13:26"])
        XCTAssertEqual(Diagnostics.statusParts(state: .done, reason: nil, events: [event(.publish, "x")], timeZone: utc),
                       ["done", "stage: publish", "22:13:20"])
        XCTAssertEqual(Diagnostics.statusParts(state: .failed, reason: "x", events: [], timeZone: utc), ["failed · x"])
    }

    func testPlainTextExport() {
        var s = avc(bitrate: 12)
        s.audio = .aac(bitrate: 192_000)
        let text = Diagnostics.text(Diagnostics.Input(fileName: "interview.mp4", sourcePath: "/Volumes/A/interview.mp4",
                                                      presetName: "H.264 — Review (modified)", settings: s, state: .failed,
                                                      reason: "The destination volume is full.", events: failedRun,
                                                      appVersion: "1.0.0", osVersion: "macOS 27.2"), timeZone: utc)
        for needle in ["App: QME 1.0.0 · macOS 27.2", "File: interview.mp4", "Source: /Volumes/A/interview.mp4",
                       "Preset: H.264 — Review (modified)",
                       "Settings: H.264 · MP4 · size: source size · bitrate: 12 Mb/s · keyframe: auto · audio: AAC 192k",
                       "State: failed", "Error: The destination volume is full.", "Stage reached: encode",
                       "Pipeline: probe ✓ · plan ✓ · filter ✓ · write ✓ · encode ✕ · read not reached",
                       "Events (7):", "22:13:20 probe   Probed 1920x1080 25 fps",
                       "22:13:25 encode  Failed: The destination volume is full."] {
            XCTAssertTrue(text.contains(needle), "missing: \(needle)\n\(text)")
        }
        XCTAssertFalse(text.contains("0.0000"), "no raw floats")
    }

    func testExportOfAJobWithoutEventsSaysSo() {
        let text = Diagnostics.text(Diagnostics.Input(fileName: "a.mov", sourcePath: "/a.mov", presetName: "P", settings: avc(.proRes422HQ),
                                                      state: .done, reason: nil, events: [], appVersion: "dev", osVersion: "macOS 14.5.1"))
        XCTAssertTrue(text.contains("(none recorded)"))
        XCTAssertTrue(text.contains("Settings: ProRes 422 HQ · MOV · size: source size · audio: copy"))
    }

    func testOSVersionText() {
        XCTAssertEqual(Diagnostics.osVersionText(OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0)), "macOS 27.2")
        XCTAssertEqual(Diagnostics.osVersionText(OperatingSystemVersion(majorVersion: 14, minorVersion: 5, patchVersion: 1)), "macOS 14.5.1")
    }
}

// MARK: - 4. Restart mid-queue

final class R1bLaunchRecoveryTests: XCTestCase {
    /// queue.json as the app wrote it at the start of a job (state running, output named), source `src`.
    private func queueJSON(source: String, output: String) -> String {
        #"{"jobs":[{"id":"6F1E6A5E-0000-4000-8000-000000000001","sourcePath":"\#(source)","presetID":"h264","presetName":"H.264 — Review","state":"running","outputPath":"\#(output)","realtime":2.5,"presetBaseline":{"codec":"h264","container":"mp4","audio":"passthrough","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}},"settings":{"codec":"h264","container":"mp4","audio":"passthrough","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}}},{"id":"6F1E6A5E-0000-4000-8000-000000000002","sourcePath":"\#(source)","presetID":"h264","presetName":"H.264 — Review","state":"waiting","presetBaseline":{"codec":"h264","container":"mp4","audio":"passthrough","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}},"settings":{"codec":"h264","container":"mp4","audio":"passthrough","colorTags":{},"geometry":{"fit":"fit","cropLeft":0,"cropRight":0,"cropTop":0,"cropBottom":0}}}],"version":1}"#
    }

    func testARunningJobComesBackWaitingAndItsPartFileIsRemoved() throws {
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }
        let src = d.appendingPathComponent("clip.mov")
        let out = d.appendingPathComponent("clip – H.264.mp4")
        let part = d.appendingPathComponent("clip – H.264.part.mp4")
        let unrelated = d.appendingPathComponent("clip – H.264.part.mov")
        for u in [src, part, unrelated] { try Data([1, 2, 3]).write(to: u) }

        let snap = try JSONFileStore<QueueSnapshot>.decode(Data(queueJSON(source: src.path, output: out.path).utf8))
        let r = LaunchRecovery.recover(snap, sourceExists: { FileManager.default.fileExists(atPath: $0) })

        XCTAssertEqual(r.jobs.map(\.job.state), [.waiting, .waiting], "never running, never done")
        XCTAssertNil(r.jobs[0].job.outputPath)
        XCTAssertNil(r.jobs[0].job.realtime)
        XCTAssertTrue(r.jobs.allSatisfy(\.needsProbe))
        XCTAssertEqual(r.removedParts, [part.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path), "the .part of the interrupted job is gone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "only the engine's exact .part name is touched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path), "the source is never touched")
    }

    func testAFinishedFileAndAWaitingJobsPartAreLeftAlone() throws {
        let d = tempDir(); defer { try? FileManager.default.removeItem(at: d) }
        let final = d.appendingPathComponent("a – H.264.mp4")
        try Data([1]).write(to: final)
        let s = avc()
        let waiting = StoredJob(id: UUID(), sourcePath: "/s.mov", presetID: "h264", presetName: "H.264", presetBaseline: s, settings: s,
                                state: .waiting, outputPath: final.path)
        let r = LaunchRecovery.recover(QueueSnapshot(jobs: [waiting]), sourceExists: { _ in true })
        XCTAssertEqual(r.removedParts, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.path))
    }

    func testPartNameMirrorsTheEnginesRule() {
        // The engine's `partURL(for:)` is covered by R1bPartNameTests in QMECoreTests with the same literals.
        XCTAssertEqual(StaleOutput.partPath(forOutput: "/a/b/clip – H.264.mp4"), "/a/b/clip – H.264.part.mp4")
        XCTAssertEqual(StaleOutput.partPath(forOutput: "/a/b/x.y.mov"), "/a/b/x.y.part.mov")
    }

    func testRecoveryNeverStartsTheQueue() throws {
        // Nothing in the recovery result is `running`; the app's `queueRunning` starts false and only the
        // user (or the debug flag --start-queue) sets it.
        let snap = try JSONFileStore<QueueSnapshot>.decode(Data(queueJSON(source: "/nowhere/s.mov", output: "/nowhere/o.mp4").utf8))
        let r = LaunchRecovery.recover(snap, sourceExists: { _ in false })
        XCTAssertFalse(r.jobs.contains { $0.job.state == .running })
        XCTAssertEqual(r.jobs.map(\.job.state), [.failed, .failed])
    }
}

// MARK: - 5. Readable messages

final class R1bReadableTests: XCTestCase {
    func testAMissingSourceSaysItIsMissingAndWhere() {
        let err = ProbeError.unreadableAsset("The operation could not be completed")
        let text = Plain.probeFailure(err, sourcePath: "/Volumes/Gone/clip.mov", sourceExists: false)
        XCTAssertTrue(text.contains("missing"))
        XCTAssertTrue(text.contains("/Volumes/Gone/clip.mov"))
        XCTAssertFalse(text.contains("The operation could not be completed"))
        // A file that exists keeps the real reason.
        XCTAssertTrue(Plain.probeFailure(err, sourcePath: "/x.mov", sourceExists: true).contains("The operation could not be completed"))
    }

    func testAConversionWhoseSourceVanishedSaysSo() {
        let text = Plain.convertFailure(PipelineError.readerFailed("x"), sourcePath: "/a/b.mov", sourceExists: false)
        XCTAssertTrue(text.contains("missing") && text.contains("/a/b.mov"))
        XCTAssertEqual(Plain.convertFailure(PipelineError.cancelled, sourcePath: "/a/b.mov", sourceExists: false), "Cancelled. Nothing was written.")
    }

    func testARestoredJobWithoutItsSourceNamesThePath() {
        let s = avc()
        let job = StoredJob(id: UUID(), sourcePath: "/Volumes/Gone/a.mov", presetID: "h264", presetName: "H.264", presetBaseline: s, settings: s, state: .waiting)
        let r = QueueRestore.restore(QueueSnapshot(jobs: [job]), sourceExists: { _ in false })
        XCTAssertEqual(r[0].job.state, .failed)
        XCTAssertTrue(r[0].job.reason?.contains("/Volumes/Gone/a.mov") == true)
    }

    func testNoIssueTextContainsARawFloat() {
        let raw = try! NSRegularExpression(pattern: #"\d\.\d{4,}"#)
        let issues: [JobIssue] = [.conformRateUnsupported(29.970029970029), .bitrateOutOfRange(0.30000000000000004), .keyframeOutOfRange(0.1 + 0.2),
                                  .trimOutPastEnd(duration: 5.123456789), .aacTooManyChannels(10)]
        for i in issues {
            for text in [i.message, i.tagText] {
                XCTAssertNil(raw.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), text)
            }
        }
        XCTAssertEqual(JobIssue.conformRateUnsupported(29.970029970029).message, "29.97 fps is not a supported frame rate.")
        XCTAssertEqual(FrameRates.label(12.3456789), "12.346")
    }

    func testJobWarningsBecomeWarningLinesOfTheDiagnosticsLog() {
        let when = Date(timeIntervalSince1970: 1_000)
        let lines = Diagnostics.warningEvents(["the source has an alpha channel; the Apple ProRes 4444 output is written without alpha", "", "  ", "tmcd track(s): 0 of 1 survived the copy"], at: when)
        XCTAssertEqual(lines.map(\.message), ["Warning: the source has an alpha channel; the Apple ProRes 4444 output is written without alpha",
                                             "Warning: tmcd track(s): 0 of 1 survived the copy"])
        XCTAssertTrue(lines.allSatisfy { $0.stage == .publish && $0.date == when })
        XCTAssertTrue(Diagnostics.warningEvents([]).isEmpty)
        // A finished job's strip is unchanged by the added lines.
        let base = [event(.probe, "p"), event(.plan, "x"), event(.write, "w"), event(.encode, "e"), event(.read, "r"), event(.verify, "v"), event(.publish, "Published")]
        XCTAssertEqual(Diagnostics.strip(events: base + lines, state: .done), Diagnostics.strip(events: base, state: .done))
        XCTAssertEqual(Diagnostics.logLine(lines[1], timeZone: TimeZone(identifier: "UTC")!), "00:16:40 publish Warning: tmcd track(s): 0 of 1 survived the copy")
    }
}

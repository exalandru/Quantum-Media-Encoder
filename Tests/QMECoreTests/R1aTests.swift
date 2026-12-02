import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
@testable import QMECore

/// Presented AAC sample count from the COMPRESSED packets: sum of the packets' frames minus the start/end trims the
/// reader attaches. Deterministic. The PCM-decoded count of an AAC file is NOT: measured on aac-zero-editlist.mp4 with
/// 300 identical read-only loops, AVAssetReader's PCM output has 193,024 samples 276 times and 192,512 (one 512-sample
/// half-packet less) 24 times, with the same file, same range, no writer involved.
enum R1aAudio {
    static func presentedSamples(_ track: AVAssetTrack, in asset: AVAsset) async throws -> Int {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { throw PipelineError.readerFailed("cannot read packets") }
        var total = 0
        func samples(_ key: CFString, _ b: CMSampleBuffer) -> Int {
            guard let v = CMGetAttachment(b, key: key, attachmentModeOut: nil) else { return 0 }
            let t = CMTimeMakeFromDictionary(unsafeDowncast(v as AnyObject, to: CFDictionary.self))
            return t.isValid ? Int(t.value) : 0
        }
        while let b = output.copyNextSampleBuffer() {
            let packets = CMSampleBufferGetNumSamples(b)
            guard packets > 0, let fd = CMSampleBufferGetFormatDescription(b),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else { continue }
            let n = packets * Int(asbd.mFramesPerPacket)
            total += n - samples(kCMSampleBufferAttachmentKey_TrimDurationAtStart, b) - samples(kCMSampleBufferAttachmentKey_TrimDurationAtEnd, b)
        }
        return total
    }
}

/// R1a engine fixes. Item 1: AAC audio copy of a file without an explicit audio edit list.
final class R1aAudioPrimingTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-r1a-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// 4 s, 160x96, H.264 + mono AAC with a flash+beep event every 0.5 s. Made by ffmpeg with
    /// `-use_editlist 0` (see Fixtures/README.md): no `elst` box at all. AVAssetWriter cannot produce this shape.
    static var noEditListFixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/aac-no-editlist.mp4")
    }

    /// The discriminator the fix relies on, per fixture shape (what AVFoundation attaches to the first packet).
    func testTheReaderMarksOnlyAFileWithoutAuthoritativePrimingAsImplicit() async throws {
        let writerMade = dir.appendingPathComponent("writer.mov")
        var spec = ClipSpec(); spec.codec = "avc1"; spec.frames = 60; spec.audio = .aac; spec.tags = tags709
        try await makeClip(at: writerMade, spec)
        let cases: [(URL, Bool)] = [
            (Self.fixture("aac-fragmented.mp4"), true),
            (Self.fixture("aac-no-editlist.mp4"), false),
            (Self.fixture("aac-zero-editlist.mp4"), false),
            (writerMade, false),
        ]
        for (url, implicit) in cases {
            let asset = AVURLAsset(url: url)
            let track = try await asset.loadTracks(withMediaType: .audio).first!
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var first: CMSampleBuffer?
            while let buffer = output.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(buffer) > 0 { first = buffer; break } }
            XCTAssertEqual(AudioPlanner.startTrimIsImplicit(first), implicit, url.lastPathComponent)
            reader.cancelReading()
        }
    }

    private func decodedFrames(_ url: URL) async throws -> (frames: Int, rate: Double) {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio).first!
        return (try await R1aAudio.presentedSamples(track, in: asset), 0)
    }

    /// Source and copy must present the same sound at the same time against the picture.
    private func assertSameAudioAsSource(_ source: URL, container: OutputContainer, codec: OutputCodec,
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let out = dir.appendingPathComponent("out-\(UUID().uuidString).\(container.rawValue)")
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: container, codec: codec, audio: .passthrough), destination: out)
        XCTAssertTrue(result.audioPassedThrough, file: file, line: line)

        let before = try await decodedFrames(source), after = try await decodedFrames(out)
        // Equal up to the 1/600 s grid of the movie header's edit duration (80 samples at 48 kHz); a double-removed
        // priming is 2112.
        XCTAssertEqual(Double(after.frames), Double(before.frames), accuracy: 80, "the copy must decode to the same number of audio frames", file: file, line: line)
        XCTAssertEqual(after.rate, before.rate, file: file, line: line)

        // What AVFoundation presents as the track's length: the double-removed priming shows here (2 × 2112
        // samples = 88 ms off at 48 kHz instead of 44 ms), and in the length players honour.
        let r0 = try await AVURLAsset(url: source).loadTracks(withMediaType: .audio).first!.load(.timeRange)
        let r1 = try await AVURLAsset(url: out).loadTracks(withMediaType: .audio).first!.load(.timeRange)
        XCTAssertEqual(r1.duration.seconds, r0.duration.seconds, accuracy: 0.002, "presented audio length", file: file, line: line)

        let m0 = try await SyncWitness.measure(url: source), m1 = try await SyncWitness.measure(url: out)
        XCTAssertEqual(m1.flashes.count, m0.flashes.count, file: file, line: line)
        XCTAssertEqual(m1.beeps.count, m0.beeps.count, file: file, line: line)
        XCTAssertGreaterThan(m0.beeps.count, 4, file: file, line: line)
        for (a, b) in zip(m0.flashes, m1.flashes) { XCTAssertEqual(a, b, accuracy: 0.0005, "flash moved", file: file, line: line) }
        // A beep may only move by less than a millisecond (one AAC priming would be 44 ms).
        for (a, b) in zip(m0.beeps, m1.beeps) { XCTAssertEqual(a, b, accuracy: 0.001, "the sound moved against the picture", file: file, line: line) }
    }

    static func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
    }

    func testAACCopyWithoutEditListToMOVKeepsTheSourcePresentation() async throws {
        try await assertSameAudioAsSource(Self.noEditListFixture, container: .mov, codec: .proRes422HQ)
    }

    func testAACCopyWithoutEditListToMP4KeepsTheSourcePresentation() async throws {
        try await assertSameAudioAsSource(Self.noEditListFixture, container: .mp4, codec: .h264)
    }

    /// The shape of the real failure (a non-Apple muxer, priming only implied): AVFoundation hands the first
    /// 17 packets over as ONE buffer with a 2112-sample start trim and the writer shortened the copy by
    /// 2112 samples. Before the fix: "Audio mismatch: duration 3.933 s vs source 3.977 s".
    func testAACCopyOfAFragmentedMP4KeepsTheSourcePresentationInMOVAndMP4() async throws {
        try await assertSameAudioAsSource(Self.fixture("aac-fragmented.mp4"), container: .mov, codec: .proRes422HQ)
        try await assertSameAudioAsSource(Self.fixture("aac-fragmented.mp4"), container: .mp4, codec: .h264)
    }

    /// An edit list that starts at media time 0 and a reader that attaches no trim: nothing to drop, nothing changes.
    func testAACCopyWithAZeroStartEditListKeepsTheSourcePresentation() async throws {
        try await assertSameAudioAsSource(Self.fixture("aac-zero-editlist.mp4"), container: .mp4, codec: .h264)
    }

    /// The other direction must keep working: a writer-made file states its priming in an edit list.
    func testAACCopyWithExplicitEditListStillKeepsTheSourcePresentation() async throws {
        let source = dir.appendingPathComponent("explicit.mov")
        var spec = ClipSpec(); spec.codec = "avc1"; spec.frames = 90; spec.audio = .aac; spec.tags = tags709
        try await makeClip(at: source, spec)
        let before = try await decodedFrames(source)
        for (container, codec) in [(OutputContainer.mov, OutputCodec.proRes422HQ), (.mp4, .h264)] {
            let out = dir.appendingPathComponent("explicit-out.\(container.rawValue)")
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: container, codec: codec), destination: out, overwrite: true)
            let after = try await decodedFrames(out)
            XCTAssertEqual(Double(after.frames), Double(before.frames), accuracy: 80, "\(container)")
        }
    }
}

/// Item 2: untagged sources below 720 lines are assumed BT.601 (visibly), HD stays BT.709.
final class R1aAssumedColorTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-r1a-color-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func source(width: Int, height: Int, tags: (primaries: String?, transfer: String?, matrix: String?)? = nil) async throws -> URL {
        var spec = ClipSpec(); spec.frames = 6; spec.width = width; spec.height = height; spec.tags = tags
        let url = dir.appendingPathComponent("src-\(width)x\(height)-\(UUID().uuidString.prefix(4)).mov")
        try await makeClip(at: url, spec)
        return url
    }

    func testTheRuleByHeight() {
        let hd = AssumedColor.rule(height: 720), pal = AssumedColor.rule(height: 576), ntsc = AssumedColor.rule(height: 480)
        XCTAssertEqual(hd.label, "BT.709"); XCTAssertEqual(hd.matrix, AVVideoYCbCrMatrix_ITU_R_709_2)
        XCTAssertEqual(pal.label, "BT.601"); XCTAssertEqual(pal.matrix, AVVideoYCbCrMatrix_ITU_R_601_4)
        XCTAssertEqual(pal.primaries, AVVideoColorPrimaries_EBU_3213)
        XCTAssertEqual(pal.transfer, AVVideoTransferFunction_ITU_R_709_2)
        XCTAssertEqual(ntsc.primaries, AVVideoColorPrimaries_SMPTE_C)
        XCTAssertEqual(AssumedColor.rule(height: 704).primaries, AVVideoColorPrimaries_SMPTE_C)
        XCTAssertEqual(AssumedColor.rule(height: 719).label, "BT.601")
    }

    private func check(width: Int, height: Int, primaries: String, codec: OutputCodec = .h264,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let src = try await source(width: width, height: height)
        let report = try await Pipeline.probe(src)
        XCTAssertEqual(report.assumedColorFields, ["primaries", "transfer", "matrix"], file: file, line: line)
        XCTAssertEqual(report.assumedColorLabel, "BT.601", file: file, line: line)
        XCTAssertEqual(report.assumedColorValues["primaries"], primaries, file: file, line: line)
        XCTAssertEqual(report.assumedColorValues["matrix"], AVVideoYCbCrMatrix_ITU_R_601_4, file: file, line: line)
        let out = dir.appendingPathComponent("out-\(width)x\(height).mov")
        let result = try await Pipeline.convert(url: src, recipe: Recipe(container: .mov, codec: codec), destination: out)
        XCTAssertEqual(result.assumedColorFields, ["primaries", "transfer", "matrix"], file: file, line: line)
        XCTAssertEqual(result.assumedColorValues, report.assumedColorValues, file: file, line: line)
        let tags = try await readFacts(out).tags
        XCTAssertEqual(tags.primaries, primaries, file: file, line: line)
        XCTAssertEqual(tags.transfer, AVVideoTransferFunction_ITU_R_709_2, file: file, line: line)
        XCTAssertEqual(tags.matrix, AVVideoYCbCrMatrix_ITU_R_601_4, file: file, line: line)
    }

    func testUntagged854x480ConvertsAsBT601() async throws { try await check(width: 854, height: 480, primaries: AVVideoColorPrimaries_SMPTE_C) }
    func testUntagged720x576ConvertsWithEBU3213() async throws { try await check(width: 720, height: 576, primaries: AVVideoColorPrimaries_EBU_3213) }
    func testUntagged1248x704ConvertsAsBT601() async throws { try await check(width: 1248, height: 704, primaries: AVVideoColorPrimaries_SMPTE_C) }

    func testUntaggedHDStaysBT709AndAssumesTheValues() async throws {
        let src = try await source(width: 1280, height: 720)
        let report = try await Pipeline.probe(src)
        XCTAssertEqual(report.assumedColorLabel, "BT.709")
        XCTAssertEqual(report.assumedColorValues["matrix"], AVVideoYCbCrMatrix_ITU_R_709_2)
    }

    func testPartiallyTaggedSDSourceKeepsItsDeclaredField() async throws {
        // Declared: matrix 709 (odd for SD, but declared). Missing primaries + transfer → SD assumption.
        let src = try await source(width: 854, height: 480, tags: (nil, nil, tags709.matrix))
        let report = try await Pipeline.probe(src)
        XCTAssertEqual(report.assumedColorFields, ["primaries", "transfer"])
        let out = dir.appendingPathComponent("partial.mov")
        let result = try await Pipeline.convert(url: src, recipe: Recipe(container: .mov, codec: .h264), destination: out)
        XCTAssertEqual(result.assumedColorFields, ["primaries", "transfer"])
        let tags = try await readFacts(out).tags
        XCTAssertEqual(tags.matrix, tags709.matrix, "the declared field is never changed")
        XCTAssertEqual(tags.primaries, AVVideoColorPrimaries_SMPTE_C)
        XCTAssertEqual(tags.transfer, AVVideoTransferFunction_ITU_R_709_2)
    }
}

// MARK: - Item 3: rate control

final class R1aRateControlTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-r1a-rate-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func source(frames: Int = 90, fps: Int32 = 30, width: Int = 320, height: Int = 180) async throws -> URL {
        var spec = ClipSpec(); spec.frames = frames; spec.fps = fps; spec.width = width; spec.height = height; spec.tags = tags709
        let url = dir.appendingPathComponent("rate-src-\(UUID().uuidString.prefix(4)).mov")
        try await makeClip(at: url, spec)
        return url
    }

    func testAutoBitrateIsAPureTestedFunction() {
        XCTAssertEqual(RateControl.autoBitrateMbps(codec: .h264, width: 1920, height: 1080, fps: 25), 10.5)
        XCTAssertEqual(RateControl.autoBitrateMbps(codec: .hevc, width: 1920, height: 1080, fps: 25), 5.0)
        XCTAssertEqual(RateControl.autoBitrateMbps(codec: .hevc, width: 3840, height: 2160, fps: 30), 25.0)
        XCTAssertEqual(RateControl.autoBitrateMbps(codec: .h264, width: 160, height: 96, fps: 30), 1.0, "minimum 1 Mb/s")
        XCTAssertEqual(RateControl.autoBitrateMbps(codec: .h264, width: 1280, height: 720, fps: 29.97), 5.5, "5.52 rounds to 5.5")
        XCTAssertNil(RateControl.autoBitrateMbps(codec: .proRes422HQ, width: 1920, height: 1080, fps: 25))
        XCTAssertEqual(RateControl.keyframeFrames(seconds: 2, fps: 29.97), 60)
        XCTAssertEqual(RateControl.keyframeFrames(seconds: 0.1, fps: 5), 1)
    }

    func testOlderRecipeJSONStillDecodesAndNewValuesRoundTrip() throws {
        let legacy = Data(#"{"container":"mov","codec":"h264","audio":"passthrough","colorTags":{}}"#.utf8)
        let old = try JSONDecoder().decode(Recipe.self, from: legacy)
        XCTAssertNil(old.bitrateMbps)
        XCTAssertNil(old.keyframeIntervalSeconds)
        let new = Recipe(container: .mp4, codec: .hevc, bitrateMbps: 12.5, keyframeIntervalSeconds: 1.5)
        XCTAssertEqual(try JSONDecoder().decode(Recipe.self, from: JSONEncoder().encode(new)), new)
    }

    func testRangesAndUnsupportedCodecsAreRefusedWithTypedErrorsBeforeAnyFile() async throws {
        let src = try await source(frames: 6)
        let before = listing(dir)
        func expect(_ error: PipelineError, _ recipe: Recipe, file: StaticString = #filePath, line: UInt = #line) async {
            do {
                _ = try await Pipeline.convert(url: src, recipe: recipe, destination: dir.appendingPathComponent("never.mov"))
                XCTFail("expected \(error)", file: file, line: line)
            } catch let e as PipelineError { XCTAssertEqual(e, error, file: file, line: line) }
            catch { XCTFail("\(error)", file: file, line: line) }
        }
        await expect(.bitrateOutOfRange(0.4), Recipe(container: .mov, codec: .h264, bitrateMbps: 0.4))
        await expect(.bitrateOutOfRange(801), Recipe(container: .mov, codec: .hevc, bitrateMbps: 801))
        await expect(.keyframeIntervalOutOfRange(0.05), Recipe(container: .mov, codec: .h264, keyframeIntervalSeconds: 0.05))
        await expect(.keyframeIntervalOutOfRange(61), Recipe(container: .mov, codec: .h264, keyframeIntervalSeconds: 61))
        await expect(.rateControlUnsupported(codec: "ProRes 422 HQ"), Recipe(container: .mov, codec: .proRes422HQ, bitrateMbps: 10))
        await expect(.rateControlUnsupported(codec: "ProRes 4444"), Recipe(container: .mov, codec: .proRes4444, keyframeIntervalSeconds: 1))
        await expect(.rateControlUnsupported(codec: "Video copy"), Recipe(container: .mov, codec: .h264, copyVideo: true, bitrateMbps: 10))
        XCTAssertEqual(listing(dir), before)
        // The boundaries themselves are accepted.
        XCTAssertNoThrow(try RateControl.validate(Recipe(container: .mov, codec: .h264, bitrateMbps: 0.5, keyframeIntervalSeconds: 0.1)))
        XCTAssertNoThrow(try RateControl.validate(Recipe(container: .mov, codec: .h264, bitrateMbps: 800, keyframeIntervalSeconds: 60)))
    }

    private func keyframeGap(_ url: URL) async throws -> (longest: Int, count: Int) {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output); reader.startReading()
        var samples: [(Double, Bool)] = []
        while let b = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(b) > 0 else { continue }
            let att = CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[CFString: Any]]
            samples.append((CMSampleBufferGetPresentationTimeStamp(b).seconds, (att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true))
        }
        samples.sort { $0.0 < $1.0 }
        let keys = samples.indices.filter { samples[$0].1 }
        var longest = 0
        for (a, b) in zip(keys, keys.dropFirst()) { longest = max(longest, b - a) }
        return (longest, keys.count)
    }

    func testAskedBitrateAndKeyframeIntervalReachTheEncoderAndAreVerified() async throws {
        let src = try await source(frames: 120)
        let out = dir.appendingPathComponent("rc.mp4")
        let result = try await Pipeline.convert(
            url: src, recipe: Recipe(container: .mp4, codec: .h264, bitrateMbps: 3, keyframeIntervalSeconds: 0.5), destination: out)
        XCTAssertEqual(result.bitrateMbps, 3)
        XCTAssertEqual(result.keyframeIntervalFrames, 15)
        XCTAssertNotNil(result.measuredBitrateMbps)
        let gap = try await keyframeGap(out)
        XCTAssertLessThanOrEqual(gap.longest, 15)
        XCTAssertGreaterThan(gap.count, 4, "120 frames at one key frame per 15 frames or fewer")
        XCTAssertEqual(result.maxKeyframeDistanceFrames, gap.longest)
    }

    func testAutoValuesAreTheOnesWrittenForTheOutputSizeAndRate() async throws {
        let src = try await source(frames: 90, fps: 30, width: 640, height: 360)
        // Resized + conformed: auto follows the OUTPUT geometry and rate, not the source's.
        let out = dir.appendingPathComponent("auto.mov")
        let result = try await Pipeline.convert(
            url: src, recipe: Recipe(container: .mov, codec: .hevc, conformFPS: 25, size: OutputSize(width: 1280, height: 720)),
            destination: out)
        XCTAssertEqual(result.bitrateMbps, RateControl.autoBitrateMbps(codec: .hevc, width: 1280, height: 720, fps: 25))
        XCTAssertEqual(result.keyframeIntervalFrames, 50)
        let gap = try await keyframeGap(out)
        XCTAssertLessThanOrEqual(gap.longest, 50)
    }

    func testProResCarriesNoRateControlFields() async throws {
        let src = try await source(frames: 6)
        let result = try await Pipeline.convert(url: src, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                                destination: dir.appendingPathComponent("p.mov"))
        XCTAssertNil(result.bitrateMbps)
        XCTAssertNil(result.keyframeIntervalFrames)
        XCTAssertNil(result.maxKeyframeDistanceFrames)
        XCTAssertNotNil(result.measuredBitrateMbps)
    }

    func testVerificationFailsClosedWhenKeyFramesAreTooFarApart() async throws {
        let src = try await source(frames: 60)
        var hooks = PipelineHooks()
        hooks.keyframeGapSkew = 1000
        let before = listing(dir)
        do {
            _ = try await Pipeline.run(url: src, recipe: Recipe(container: .mov, codec: .h264), destination: dir.appendingPathComponent("x.mov"),
                                       overwrite: false, progress: nil, hooks: hooks)
            XCTFail("must fail closed")
        } catch let error as PipelineError {
            guard case .keyframeIntervalExceeded(_, let allowed) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(allowed, 60)
            XCTAssertEqual(error.stage, .verify)
        }
        XCTAssertEqual(listing(dir), before, "no output, no .part")
    }
}

// MARK: - Items 4 and 5: events and readable messages

final class R1aEventsTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-r1a-events-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [PipelineEvent] = []
        func add(_ e: PipelineEvent) { lock.lock(); items.append(e); lock.unlock() }
        var events: [PipelineEvent] { lock.lock(); defer { lock.unlock() }; return items }
        var sink: @Sendable (PipelineEvent) -> Void { { [self] e in add(e) } }
    }

    private func source(_ name: String = "ev-src.mov", audio: AudioKind? = .aac) async throws -> URL {
        var spec = ClipSpec(); spec.frames = 30; spec.tags = tags709; spec.audio = audio
        let url = dir.appendingPathComponent(name)
        try await makeClip(at: url, spec)
        return url
    }

    private func collapsed(_ events: [PipelineEvent]) -> [PipelineEvent.Stage] {
        var result: [PipelineEvent.Stage] = []
        for e in events where result.last != e.stage { result.append(e.stage) }
        return result
    }

    func testASuccessfulConversionEmitsTheStagesInOrderAndAHandfulOfEvents() async throws {
        let src = try await source()
        let log = Collector()
        let out = dir.appendingPathComponent("ev-out.mp4")
        _ = try await Pipeline.convert(url: src, recipe: Recipe(container: .mp4, codec: .h264), destination: out, events: log.sink)
        let events = log.events
        XCTAssertEqual(collapsed(events), [.probe, .plan, .filter, .write, .encode, .read, .verify, .publish])
        XCTAssertLessThan(events.count, 20, "a handful per job, not one per frame")
        XCTAssertTrue(events.allSatisfy { !$0.message.isEmpty })
        XCTAssertEqual(events.map(\.date), events.map(\.date).sorted())
        func message(_ s: PipelineEvent.Stage) -> String { events.first { $0.stage == s }!.message }
        XCTAssertTrue(message(.probe).contains("320x") || message(.probe).contains("160x96"), message(.probe))
        XCTAssertTrue(message(.filter).lowercased().contains("bypass"), message(.filter))
        XCTAssertTrue(message(.write).contains(".part.mp4"), message(.write))
        XCTAssertTrue(message(.encode).contains("H.264") && message(.encode).contains("Mb/s") && message(.encode).contains("key frame"), message(.encode))
        XCTAssertTrue(events.last!.message.contains(out.path))
        XCTAssertGreaterThanOrEqual(events.filter { $0.stage == .verify }.count, 3, "each verification is named")
        // Codable: the app persists them.
        let data = try JSONEncoder().encode(events)
        XCTAssertEqual(try JSONDecoder().decode([PipelineEvent].self, from: data), events)
    }

    func testAFilterChainIsDescribed() async throws {
        let src = try await source(audio: nil)
        let log = Collector()
        _ = try await Pipeline.convert(url: src, recipe: Recipe(container: .mov, codec: .proRes422HQ, size: OutputSize(width: 80, height: 48)),
                                       destination: dir.appendingPathComponent("f.mov"), events: log.sink)
        XCTAssertTrue(log.events.first { $0.stage == .filter }!.message.contains("resize"))
    }

    func testDestinationIsSourceFailsAtPlanWithTheErrorTextAndThePartStatus() async throws {
        let src = try await source()
        let log = Collector()
        do {
            _ = try await Pipeline.convert(url: src, recipe: Recipe(container: .mov, codec: .h264), destination: src, overwrite: true, events: log.sink)
            XCTFail("must refuse")
        } catch let error as PipelineError {
            XCTAssertEqual(error.stage, .plan)
        }
        let events = log.events
        XCTAssertEqual(events.map(\.stage), [.plan, .plan])
        XCTAssertTrue(events[0].message.contains("Refusing to write over the source"), events[0].message)
        XCTAssertTrue(events[1].message.contains(".part"), events[1].message)
    }

    func testAPoisonedFileFailsAtProbe() async throws {
        let bad = dir.appendingPathComponent("bad.mov")
        try Data("not a movie at all".utf8).write(to: bad)
        let log = Collector()
        let before = listing(dir)
        do {
            _ = try await Pipeline.convert(url: bad, recipe: Recipe(container: .mov, codec: .h264), destination: dir.appendingPathComponent("o.mov"), events: log.sink)
            XCTFail("must refuse")
        } catch is ProbeError {}
        XCTAssertEqual(log.events.map(\.stage), [.probe, .probe])
        XCTAssertTrue(log.events[0].message.hasPrefix("Failed: macOS cannot read this file"), log.events[0].message)
        XCTAssertEqual(listing(dir), before)
    }

    func testAFailureDuringVerificationIsReportedAtVerifyAndThePartIsReportedRemoved() async throws {
        let src = try await source(audio: nil)
        let log = Collector()
        var hooks = PipelineHooks(); hooks.keyframeGapSkew = 999
        do {
            _ = try await Pipeline.run(url: src, recipe: Recipe(container: .mov, codec: .h264), destination: dir.appendingPathComponent("o.mov"),
                                       overwrite: false, progress: nil, hooks: hooks, events: log.sink)
            XCTFail()
        } catch {}
        let events = log.events
        XCTAssertEqual(collapsed(events), [.probe, .plan, .filter, .write, .encode, .read, .verify])
        XCTAssertTrue(events[events.count - 2].message.hasPrefix("Failed: Key-frame check failed"), events[events.count - 2].message)
        XCTAssertTrue(events.last!.message.contains("was removed"), events.last!.message)
        XCTAssertEqual(events.last!.stage, .verify)
    }

    func testCancellationLandsAtTheStageReached() async throws {
        var spec = ClipSpec(); spec.frames = 60; spec.tags = tags709
        let src = dir.appendingPathComponent("c.mov")
        try await makeClip(at: src, spec)
        let log = Collector()
        var hooks = PipelineHooks()
        hooks.onVideoSample = { _ in throw PipelineError.cancelled }
        do {
            _ = try await Pipeline.run(url: src, recipe: Recipe(container: .mov, codec: .h264), destination: dir.appendingPathComponent("o.mov"),
                                       overwrite: false, progress: nil, hooks: hooks, events: log.sink)
            XCTFail()
        } catch let error as PipelineError { XCTAssertEqual(error, .cancelled); XCTAssertNil(error.stage) }
        XCTAssertTrue(log.events.dropLast().last!.message.hasPrefix("Failed: Cancelled"))
    }

    // MARK: Item 5

    func testReadableFormatting() {
        XCTAssertEqual(Readable.seconds(50.279333333333334), "50.279 s")
        XCTAssertEqual(Readable.milliseconds(0.04333), "43 ms")
        XCTAssertEqual(Readable.milliseconds(0.0443), "44 ms")
        XCTAssertEqual(Readable.milliseconds(0.0001), "under 1 ms")
        XCTAssertEqual(Readable.milliseconds(-0.0213333), "21 ms")
        XCTAssertEqual(Readable.fps(29.97002997), "29.97 fps")
        XCTAssertEqual(Readable.fps(25), "25 fps")
        XCTAssertEqual(Readable.fps(23.976023976), "23.976 fps")
        XCTAssertEqual(Readable.count(1259), "1,259")
        XCTAssertEqual(Readable.count(2_417_664), "2,417,664")
        XCTAssertEqual(Readable.count(12), "12")
        XCTAssertEqual(Readable.mbps(10.5), "10.5 Mb/s")
        XCTAssertEqual(Readable.mbps(4), "4 Mb/s")
        XCTAssertEqual(Readable.hertz(48000), "48 kHz")
        XCTAssertEqual(Readable.hertz(44100), "44.1 kHz")
        XCTAssertEqual(Readable.bytes(29_000_000), "29 MB")
        XCTAssertEqual(Readable.difference(-0.04433), "44 ms shorter than the source")
    }

    func testNoErrorDescriptionContainsARawFloatingPointNumber() {
        let errors: [PipelineError] = [
            .conformUnsupported(29.970029970029969), .durationMismatch(source: 50.32266666666667, written: 50.279333333333334),
            .trimDurationInvalid(0.0), .trimStartBeyondSource(start: 61.123456789, sourceDuration: 50.32266666666667),
            .audioMismatch("the copied audio is \(Readable.difference(-0.0433333)) (\(Readable.seconds(50.279333333333334)) against \(Readable.seconds(50.32266666666667))); \(Readable.milliseconds(0.02133333)) is allowed"),
            .bitrateOutOfRange(0.123456789), .keyframeIntervalOutOfRange(61.123456789), .sourceFrameCountMismatch(source: 1259, appended: 1258),
            .frameCountMismatch(appended: 2_417_664, written: 2_417_000), .audioBitrateUnsupported(bitrate: 500_000_000, channels: 2),
            .destinationVolumeFull(folder: "/Volumes/X"), .destinationNotWritable(folder: "/x", partLeftAt: "/x/a.part.mov"),
            .keyframeIntervalExceeded(maxFrames: 1000, allowedFrames: 50),
        ]
        let rawFloat = try! NSRegularExpression(pattern: #"\d+\.\d{4,}"#)
        for error in errors {
            let text = error.errorDescription ?? ""
            XCTAssertNil(rawFloat.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), text)
        }
        XCTAssertEqual(PipelineError.durationMismatch(source: 50.32266666666667, written: 50.279333333333334).errorDescription,
                       "Duration mismatch: the output video is 43 ms shorter than the source (50.279 s against 50.323 s)")
        XCTAssertEqual(PipelineError.conformUnsupported(29.97003).errorDescription?.hasPrefix("Frame-rate conform to 29.97 fps"), true)
    }
}

// MARK: - Item 6: failure matrix

final class R1aFailureMatrixTests: XCTestCase {
    private var dir: URL!
    private var mounts: [URL] = []
    private var lockedFolders: [URL] = []

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-r1a-fail-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// Always runs, also after a failed assertion: detach every image, unlock every folder, delete the scratch.
    override func tearDown() {
        for folder in lockedFolders { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        for mount in mounts { _ = Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// A small APFS volume (20 MB), mounted for the duration of the test.
    private func smallVolume() throws -> URL {
        let image = dir.appendingPathComponent("small.dmg")
        let mount = dir.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let created = Self.run("/usr/bin/hdiutil", ["create", "-size", "20m", "-fs", "APFS", "-volname", "QMEFull", "-ov", image.path])
        guard created.status == 0 else { throw XCTSkip("cannot create a disk image here: \(created.output)") }
        let attached = Self.run("/usr/bin/hdiutil", ["attach", image.path, "-nobrowse", "-mountpoint", mount.path])
        guard attached.status == 0 else { throw XCTSkip("cannot attach the disk image: \(attached.output)") }
        mounts.append(mount)
        return mount
    }

    private func digest(_ url: URL) throws -> (size: Int, modified: Date?, head: Data) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return (attrs[.size] as? Int ?? -1, attrs[.modificationDate] as? Date, try handle.read(upToCount: 65536) ?? Data())
    }

    func testDiskFullGivesATypedErrorLeavesNoPartAndTheSourceUntouched() async throws {
        let volume = try smallVolume()
        // Incompressible 720p ProRes source on the normal disk, bigger than the 20 MB volume.
        var spec = ClipSpec(); spec.frames = 60; spec.width = 1280; spec.height = 720; spec.tags = tags709; spec.noise = true
        let src = dir.appendingPathComponent("big.mov")
        try await makeClip(at: src, spec)
        let size = (try FileManager.default.attributesOfItem(atPath: src.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(size, 25_000_000, "the fixture must not fit the 20 MB volume")
        let sourceBefore = try digest(src)

        let destination = volume.appendingPathComponent("out.mov")
        let log = R1aEventsTests.Collector()
        do {
            _ = try await Pipeline.convert(url: src, recipe: Recipe(container: .mov, codec: .proRes422HQ), destination: destination, events: log.sink)
            XCTFail("a 20 MB volume cannot hold this output")
        } catch let error as PipelineError {
            guard case .destinationVolumeFull(let folder) = error else { return XCTFail("expected destinationVolumeFull, got \(error)") }
            XCTAssertEqual(URL(fileURLWithPath: folder).resolvingSymlinksInPath().path, volume.resolvingSymlinksInPath().path)
            XCTAssertTrue(error.errorDescription?.contains("volume is full") == true, error.errorDescription ?? "")
            XCTAssertEqual(error.stage, .write)
        }
        XCTAssertEqual(listing(volume).filter { !$0.hasPrefix(".") }, [], "no output and no .part on the full volume: \(listing(volume))")
        let after = try digest(src)
        XCTAssertEqual(after.size, sourceBefore.size)
        XCTAssertEqual(after.modified, sourceBefore.modified)
        XCTAssertEqual(after.head, sourceBefore.head)
        XCTAssertTrue(log.events.last!.message.contains("was removed"), log.events.last!.message)
    }

    func testPermissionLostDuringTheEncodeNamesTheFolderAndReportsTheTruthAboutThePart() async throws {
        var spec = ClipSpec(); spec.frames = 60; spec.tags = tags709
        let src = dir.appendingPathComponent("p.mov")
        try await makeClip(at: src, spec)
        let outDir = dir.appendingPathComponent("outdir")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        lockedFolders.append(outDir)
        let destination = outDir.appendingPathComponent("o.mov")
        var hooks = PipelineHooks()
        hooks.onVideoSample = { index in
            if index == 20 { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outDir.path) }
        }
        let log = R1aEventsTests.Collector()
        do {
            _ = try await Pipeline.run(url: src, recipe: Recipe(container: .mov, codec: .h264), destination: destination,
                                       overwrite: false, progress: nil, hooks: hooks, events: log.sink)
            XCTFail("the folder became read-only before the file could be moved into place")
        } catch let error as PipelineError {
            guard case .destinationNotWritable(let folder, let left) = error else { return XCTFail("expected destinationNotWritable, got \(error)") }
            XCTAssertEqual(URL(fileURLWithPath: folder).resolvingSymlinksInPath().path, outDir.resolvingSymlinksInPath().path)
            // The truth: whatever the error says about the .part must match the disk.
            let leftovers = listing(outDir)
            XCTAssertFalse(leftovers.contains("o.mov"), "no destination file")
            if let left {
                XCTAssertTrue(FileManager.default.fileExists(atPath: left), "the message says the .part is at \(left)")
                XCTAssertEqual(leftovers, [URL(fileURLWithPath: left).lastPathComponent])
                XCTAssertTrue(error.errorDescription?.contains(left) == true)
                XCTAssertTrue(log.events.last!.message.contains("could NOT be removed"), log.events.last!.message)
            } else {
                XCTAssertEqual(leftovers, [], "the message says nothing is left, so nothing may be left")
                XCTAssertTrue(log.events.last!.message.contains("was removed"))
            }
            print("R1A-MEASURE permission loss: partLeftAt=\(left ?? "nil") listing=\(leftovers)")
        }
    }

    private func poisoned(_ url: URL, file: StaticString = #filePath, line: UInt = #line) async {
        let before = listing(dir)
        do {
            _ = try await Pipeline.convert(url: url, recipe: Recipe(container: .mov, codec: .h264), destination: dir.appendingPathComponent("poison-out.mov"))
            XCTFail("a poisoned file must be refused", file: file, line: line)
        } catch let error as ProbeError {
            guard case .unreadableAsset = error else { return XCTFail("\(error)", file: file, line: line) }
            XCTAssertNotNil(error.errorDescription, file: file, line: line)
        } catch { XCTFail("expected a typed probe refusal, got \(error)", file: file, line: line) }
        XCTAssertEqual(listing(dir), before, "no output, no .part", file: file, line: line)
    }

    func testATruncatedMP4WithItsIndexUpFrontIsRefusedAtProbe() async throws {
        var spec = ClipSpec(); spec.codec = "avc1"; spec.fileType = .mp4; spec.frames = 90; spec.width = 640; spec.height = 360
        spec.tags = tags709; spec.audio = .aac; spec.optimizeForNetwork = true; spec.noise = true
        let full = dir.appendingPathComponent("full.mp4")
        try await makeClip(at: full, spec)
        let data = try Data(contentsOf: full)
        let cut = dir.appendingPathComponent("cut.mp4")
        try data.prefix(data.count * 2 / 3).write(to: cut)
        try FileManager.default.removeItem(at: full)
        await poisoned(cut)
        do { _ = try await Pipeline.probe(cut); XCTFail("probe must refuse too") } catch is ProbeError {}
    }

    func testATruncatedMP4WithoutItsIndexIsRefusedAtProbe() async throws {
        var spec = ClipSpec(); spec.codec = "avc1"; spec.fileType = .mp4; spec.frames = 60; spec.tags = tags709
        let full = dir.appendingPathComponent("full2.mp4")
        try await makeClip(at: full, spec)
        let data = try Data(contentsOf: full)
        let cut = dir.appendingPathComponent("cut2.mp4")
        try data.prefix(data.count / 2).write(to: cut)
        try FileManager.default.removeItem(at: full)
        await poisoned(cut)
    }

    func testAGarbageFileWithAMovExtensionIsRefusedAtProbe() async throws {
        let garbage = dir.appendingPathComponent("garbage.mov")
        var bytes = [UInt8](repeating: 0, count: 200_000)
        var state: UInt64 = 88172645463325252
        for i in bytes.indices { state ^= state << 13; state ^= state >> 7; state ^= state << 17; bytes[i] = UInt8(truncatingIfNeeded: state) }
        try Data(bytes).write(to: garbage)
        await poisoned(garbage)
    }

    func testAnEmptyFileIsRefusedAtProbe() async throws {
        let empty = dir.appendingPathComponent("empty.mov")
        try Data().write(to: empty)
        await poisoned(empty)
    }
}

// MARK: - Follow-up: the video remux (export-session passthrough) must present the source's audio too

final class R1aRemuxAudioTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-r1a-remux-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func audioFacts(_ url: URL) async throws -> (frames: Int, range: Double) {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio).first!
        let range = try await track.load(.timeRange)
        return (try await R1aAudio.presentedSamples(track, in: asset), range.duration.seconds)
    }

    private func check(_ fixture: String, container: OutputContainer, trim: (Double, Double)?,
                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let source = R1aAudioPrimingTests.fixture(fixture)
        let out = dir.appendingPathComponent("remux-\(UUID().uuidString.prefix(4)).\(container.rawValue)")
        var recipe = Recipe(container: container, codec: .h264, copyVideo: true)
        if let trim { recipe.trim = Trim(startSeconds: trim.0, durationSeconds: trim.1) }
        let result = try await Pipeline.convert(url: source, recipe: recipe, destination: out)
        XCTAssertTrue(result.videoCopied && result.audioPassedThrough, file: file, line: line)

        let before = try await audioFacts(source), after = try await audioFacts(out)
        let m0 = try await SyncWitness.measure(url: source), m1 = try await SyncWitness.measure(url: out)
        let shift = trim?.0 ?? 0
        if trim == nil {
            XCTAssertEqual(after.range, before.range, accuracy: 0.002, "presented audio length", file: file, line: line)
            XCTAssertEqual(Double(after.frames), Double(before.frames), accuracy: 80, "decoded audio samples", file: file, line: line)
        } else {
            XCTAssertEqual(after.range, trim!.1, accuracy: 0.05, "trimmed audio length", file: file, line: line)
            XCTAssertEqual(Double(after.frames), trim!.1 * 48_000, accuracy: 1_100, "decoded samples of the window", file: file, line: line)
        }
        // Events inside the window keep their place relative to the window start; picture and sound together.
        let inWindow = { (t: Double) in trim == nil || (t >= shift && t < shift + trim!.1) }
        let f0 = m0.flashes.filter(inWindow), b0 = m0.beeps.filter(inWindow)
        XCTAssertEqual(m1.flashes.count, f0.count, file: file, line: line)
        XCTAssertEqual(m1.beeps.count, b0.count, file: file, line: line)
        for (a, b) in zip(f0, m1.flashes) { XCTAssertEqual(b, a - shift, accuracy: 0.034, "flash", file: file, line: line) }
        for (a, b) in zip(b0, m1.beeps) { XCTAssertEqual(b, a - shift, accuracy: 0.005, "the sound moved against the source timeline", file: file, line: line) }
    }

    func testRemuxOfFragmentedAACKeepsTheSourcePresentation() async throws {
        try await check("aac-fragmented.mp4", container: .mov, trim: nil)
        try await check("aac-fragmented.mp4", container: .mp4, trim: nil)
    }
    func testRemuxOfNoEditListAACKeepsTheSourcePresentation() async throws {
        try await check("aac-no-editlist.mp4", container: .mov, trim: nil)
        try await check("aac-no-editlist.mp4", container: .mp4, trim: nil)
    }
    func testRemuxOfZeroEditListAACKeepsTheSourcePresentation() async throws {
        try await check("aac-zero-editlist.mp4", container: .mp4, trim: nil)
    }
    func testTrimmedRemuxOfFragmentedAAC() async throws {
        try await check("aac-fragmented.mp4", container: .mov, trim: (1.0, 2.02))
        try await check("aac-fragmented.mp4", container: .mp4, trim: (1.0, 2.02))
    }
    func testTrimmedRemuxFromTheStartOfFragmentedAAC() async throws {
        try await check("aac-fragmented.mp4", container: .mov, trim: (0, 2.02))
        try await check("aac-fragmented.mp4", container: .mp4, trim: (0, 2.02))
    }
    func testTrimmedRemuxOfNoEditListAAC() async throws {
        try await check("aac-no-editlist.mp4", container: .mov, trim: (1.0, 2.02))
        try await check("aac-no-editlist.mp4", container: .mov, trim: (0, 2.02))
    }
}

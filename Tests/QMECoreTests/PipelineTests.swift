import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
@testable import QMECore

/// End-to-end engine tests on synthesized fixtures (AVAssetWriter in-test, no external files).
final class PipelineTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("qme-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// Tagged (709) ProRes MOV source, optionally with audio.
    private func makeSource(_ name: String = "source.mov", frames: Int = 30, audio: AudioKind? = nil,
                            mutate: (inout ClipSpec) -> Void = { _ in }) async throws -> URL {
        var spec = ClipSpec()
        spec.frames = frames
        spec.audio = audio
        spec.tags = tags709
        mutate(&spec)
        let u = url(name)
        try await makeClip(at: u, spec)
        return u
    }

    private func assertThrows(_ expected: PipelineError, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected), but it succeeded", file: file, line: line)
        } catch let error as PipelineError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("expected \(expected), got \(error)", file: file, line: line)
        }
    }

    private func assertNoNewFiles(_ before: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(listing(dir), before, "directory must be unchanged (no output, no .part)", file: file, line: line)
    }

    // MARK: - Probe

    func testProbeReadsFormatDescriptionTagsAndExactFrameCount() async throws {
        let source = try await makeSource(frames: 24)
        let report = try await Pipeline.probe(source)
        XCTAssertEqual(report.width, 160)
        XCTAssertEqual(report.height, 96)
        XCTAssertEqual(report.frameCount, 24)
        XCTAssertEqual(report.duration, 0.8, accuracy: 0.05)
        XCTAssertFalse(report.isVFR)
        XCTAssertEqual(report.container, "mov")
        XCTAssertEqual(report.primaries, tags709.primaries)
        XCTAssertEqual(report.transfer, tags709.transfer)
        XCTAssertEqual(report.matrix, tags709.matrix)
        XCTAssertEqual(report.range, "video")
        XCTAssertTrue(report.warnings.isEmpty, "a plain clip must not produce permanent noise warnings: \(report.warnings)")
        XCTAssertTrue(report.supported)
    }

    func testGarbageFileIsRefusedWithTypedProbeError() async throws {
        let garbage = url("garbage.mov")
        try Data("not a video".utf8).write(to: garbage)
        do {
            _ = try await Pipeline.probe(garbage)
            XCTFail("garbage must not probe")
        } catch is ProbeError {
            // typed refusal
        } catch {
            XCTFail("expected ProbeError, got \(error)")
        }
    }

    func testUnsupportedSourceContainerRefusedBeforeOpeningAndNothingWritten() async throws {
        // A valid movie under a container name the engine does not support. Measured:
        // AVFoundation cannot open it by extension ("Ouverture impossible"), so the
        // contract is to refuse on the extension, typed, without opening the file.
        let real = try await makeSource("real.mov")
        let mkv = url("clip.mkv")
        try FileManager.default.copyItem(at: real, to: mkv)
        do {
            _ = try await Pipeline.probe(mkv)
            XCTFail("an unsupported container must not probe")
        } catch ProbeError.unsupportedContainer(let ext) {
            XCTAssertEqual(ext, "mkv")
        }
        let before = listing(dir)
        await assertThrows(.unsupportedSource("source container \"mkv\" is not supported (mov/mp4 only)")) {
            _ = try await Pipeline.convert(url: mkv, recipe: Recipe(container: .mov, codec: .h264),
                                           destination: self.url("out.mov"))
        }
        assertNoNewFiles(before)
    }

    func testHDRSourcesRefusedAndNothingWritten() async throws {
        let pq = (primaries: AVVideoColorPrimaries_ITU_R_2020, transfer: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                  matrix: AVVideoYCbCrMatrix_ITU_R_2020)
        let hlg = (primaries: AVVideoColorPrimaries_ITU_R_2020, transfer: AVVideoTransferFunction_ITU_R_2100_HLG,
                   matrix: AVVideoYCbCrMatrix_ITU_R_2020)
        for (name, t) in [("pq.mov", pq), ("hlg.mov", hlg)] {
            let source = try await makeSource(name) { $0.tags = t }
            let report = try await Pipeline.probe(source)
            XCTAssertFalse(report.supported, name)
            let before = listing(dir)
            do {
                _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                               destination: url("out-\(name)"))
                XCTFail("\(name) must be refused")
            } catch PipelineError.unsupportedSource {
                // expected
            }
            assertNoNewFiles(before)
        }
    }

    // MARK: - Edit lists

    /// Edit-list fixture: 120-frame base clip (4 s @ 30 fps), with the given
    /// segments inserted into a new movie. Segments are
    /// (sourceStart, sourceEnd, destinationStart), inserted in REVERSE
    /// destination order (latest destination first).
    private func makeEditListSource(_ name: String,
                                    segments: [(sourceStart: Double, sourceEnd: Double, destinationStart: Double)]) async throws -> URL {
        var spec = ClipSpec()
        spec.frames = 120
        spec.tags = tags709
        let u = url(name)
        try await makeEditListClip(at: u, spec: spec, segments: segments)
        return u
    }

    private func assertEditListFixture(_ name: String, expectedFrames: Int,
                                       segments: [(sourceStart: Double, sourceEnd: Double, destinationStart: Double)],
                                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let source = try await makeEditListSource(name, segments: segments)
        let report = try await Pipeline.probe(source)
        let readerCount = try await readerFrameCount(source)
        XCTAssertEqual(report.frameCount, expectedFrames, name, file: file, line: line)
        XCTAssertEqual(report.frameCount, readerCount, "probe must count what the reader delivers", file: file, line: line)
        let out = url("\(name).out.mov")
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                                destination: out)
        XCTAssertEqual(result.framesWritten, expectedFrames, name, file: file, line: line)
        XCTAssertEqual(result.framesWritten, report.frameCount, name, file: file, line: line)
    }

    func testEditListTrimStartMidFrame() async throws {
        // 0.517 s at 30 fps — the iPhone repro's trim point.
        try await assertEditListFixture("trim-start-mid.mov", expectedFrames: 105,
                                        segments: [(0.517, 4.0, 0.0)])
    }

    func testEditListTrimStartOnFrameBoundary() async throws {
        // 0.5 s at 30 fps — exactly 15 frames.
        try await assertEditListFixture("trim-start-boundary.mov", expectedFrames: 105,
                                        segments: [(0.5, 4.0, 0.0)])
    }

    func testEditListTrimEnd() async throws {
        // Drop the last 0.5 s (15 frames).
        try await assertEditListFixture("trim-end.mov", expectedFrames: 105,
                                        segments: [(0.0, 3.5, 0.0)])
    }

    func testEditListTrimBothEnds() async throws {
        // Drop 0.5 s at both ends.
        try await assertEditListFixture("trim-both.mov", expectedFrames: 90,
                                        segments: [(0.5, 3.5, 0.0)])
    }

    func testEditListTwoSegments() async throws {
        // Two non-empty segments ([0, 1.5) and [3.0, 4.0) of the media, presented
        // contiguously at [0, 1.5) and [3.0, 4.0) of the presentation timeline).
        try await assertEditListFixture("two-segments.mov", expectedFrames: 75,
                                        segments: [(3.0, 4.0, 1.5), (0.0, 1.5, 0.0)])
    }

    // MARK: - Codec × container matrix, pixel formats

    func testEveryCodecContainerCombination() async throws {
        let source = try await makeSource(audio: .aac)
        let supported: [(OutputCodec, OutputContainer, String, String, Int?)] = [
            (.proRes422HQ, .mov, "apch", "422", nil),
            (.proRes4444, .mov, "ap4h", "444", nil),
            (.proRes4444XQ, .mov, "ap4x", "444", nil),
            (.h264, .mov, "avc1", "420", 8),
            (.h264, .mp4, "avc1", "420", 8),
            (.hevc, .mov, "hvc1", "420", 8),
            (.hevc, .mp4, "hvc1", "420", 8),
        ]
        for (codec, container, fourcc, chroma, depth) in supported {
            let out = url("out-\(codec.rawValue).\(container.rawValue)")
            let result = try await Pipeline.convert(
                url: source, recipe: Recipe(container: container, codec: codec), destination: out)
            XCTAssertEqual(result.framesWritten, 30, "\(codec)/\(container)")
            XCTAssertTrue(result.audioPassedThrough, "\(codec)/\(container)")
            let facts = try await readFacts(out)
            XCTAssertEqual(facts.video.codec, fourcc, "\(codec)/\(container)")
            XCTAssertEqual(facts.video.chroma, chroma, "\(codec)/\(container)")
            if let depth { XCTAssertEqual(facts.video.bitDepth, depth, "\(codec)/\(container)") }
            XCTAssertEqual(facts.videoPTS.count, 30)
            XCTAssertEqual(facts.audioTrackCount, 1)
        }
        XCTAssertFalse(listing(dir).contains { $0.contains(".part.") })

        for codec in [OutputCodec.proRes422HQ, .proRes4444, .proRes4444XQ] {
            let before = listing(dir)
            await assertThrows(.containerCodecUnsupported(codec: codec.rawValue, container: "mp4")) {
                _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mp4, codec: codec),
                                               destination: self.url("prores.mp4"))
            }
            assertNoNewFiles(before)
        }
    }

    func testHEVCAndH264OutputAre8BitVideoRange420() async throws {
        let source = try await makeSource()
        for codec in [OutputCodec.hevc, .h264] {
            let out = url("o-\(codec.rawValue).mp4")
            let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mp4, codec: codec),
                                                    destination: out)
            XCTAssertEqual(result.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let facts = try await readFacts(out)
            XCTAssertEqual(facts.video.chroma, "420")
            XCTAssertEqual(facts.video.bitDepth, 8)
            XCTAssertEqual(facts.tags.range, "video")
        }
    }

    func testH264SourceToH264IsFrameExact() async throws {
        // Reordered (B-frame) H.264 source — the case that used to lose a frame (90 → 89).
        let source = try await makeSource("h264.mp4", frames: 90) {
            $0.codec = "avc1"; $0.fileType = .mp4; $0.reorder = true
        }
        let report = try await Pipeline.probe(source)
        XCTAssertEqual(report.frameCount, 90)
        let out = url("h264-out.mp4")
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mp4, codec: .h264), destination: out)
        XCTAssertEqual(result.framesWritten, 90)
        let facts = try await readFacts(out)
        XCTAssertEqual(facts.videoPTS.count, 90)
        XCTAssertEqual(result.writtenDuration, report.duration, accuracy: 0.05)
    }

    func testEndSessionAtZeroIsWhatLostTheLastH264Frame() async throws {
        // Root-cause witness for the 90 → 89 mismatch: a reordered H.264 file written
        // with endSession(atSourceTime: .zero) reads back one frame short; ending the
        // session at the last sample's end keeps all of them.
        var counts: [Bool: Int] = [:]
        for endAtZero in [true, false] {
            let out = url("end-\(endAtZero).mp4")
            let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
            let spec = ClipSpec(codec: "avc1", fileType: .mp4, frames: 30, reorder: true)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: "avc1", AVVideoWidthKey: spec.width, AVVideoHeightKey: spec.height,
                AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: true],
            ])
            writer.add(input)
            XCTAssertTrue(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            for i in 0..<spec.frames {
                while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
                XCTAssertTrue(input.append(try makeFixtureSample(i, spec)))
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: endAtZero ? .zero : CMTime(value: 30, timescale: 30))
            await writer.finishWriting()
            XCTAssertEqual(writer.status, .completed)
            counts[endAtZero] = try await readFacts(out).videoPTS.count
        }
        XCTAssertEqual(counts[false], 30)
        XCTAssertEqual(counts[true], 29, "endSession(.zero) must drop the last reordered frame")
    }

    private func makeFixtureSample(_ index: Int, _ spec: ClipSpec) throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        CVPixelBufferCreate(kCFAllocatorDefault, spec.width, spec.height, kCVPixelFormatType_32BGRA,
                            attrs as CFDictionary, &pixelBuffer)
        var fd: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer!,
                                                     formatDescriptionOut: &fd)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 30),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer!, dataReady: true,
                                           makeDataReadyCallback: nil, refcon: nil, formatDescription: fd!,
                                           sampleTiming: &timing, sampleBufferOut: &sample)
        return sample!
    }

    // MARK: - Capability probe

    func testCapabilityProbeIsMeasuredAndCachedPerCodec() async throws {
        PixelFormatCapability.resetCache()
        let before = PixelFormatCapability.encodeAttempts
        let first = try await PixelFormatCapability.measure(codec: .hevc)
        let afterFirst = PixelFormatCapability.encodeAttempts
        XCTAssertEqual(afterFirst - before, 1, "one real encode attempt for the first candidate")
        let second = try await PixelFormatCapability.measure(codec: .hevc)
        XCTAssertEqual(PixelFormatCapability.encodeAttempts, afterFirst, "second call is served from the cache")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.osType, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        _ = try await PixelFormatCapability.measure(codec: .h264)
        XCTAssertEqual(PixelFormatCapability.encodeAttempts, afterFirst + 1, "cache is per codec")
    }

    func testCapabilityProbeRejectsACandidateThatAppendsButIsNotWhatItClaims() async throws {
        // 32BGRA appends fine to the HEVC encoder, but the output is 4:2:0 — a candidate
        // claiming 4:4:4 must be rejected by the read-back, not accepted because append() returned true.
        let liar = PixelFormatCandidate(osType: kCVPixelFormatType_32BGRA, label: "BGRA-as-444",
                                        chroma: "444", bitDepth: 8, range: "video")
        do {
            _ = try await PixelFormatCapability.measureUncached(codec: .hevc, candidates: [liar])
            XCTFail("must throw")
        } catch let error as PipelineError {
            XCTAssertEqual(error, .pixelFormatUnsupported(codec: "hevc", candidates: ["BGRA-as-444"]))
        }
    }

    // MARK: - Timeline

    func testSourceWithStartOffsetKeepsEveryFrameAndNoPhantomFrame() async throws {
        let source = try await makeSource("offset.mov") { $0.videoOffset = 1.5 }
        let report = try await Pipeline.probe(source)
        XCTAssertEqual(report.videoStart, 1.5, accuracy: 0.001)
        XCTAssertEqual(report.duration, 1.0, accuracy: 0.05, "video content duration, not asset.duration (2.5 s)")
        XCTAssertEqual(report.frameCount, 30)

        let out = url("offset-out.mov")
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                                destination: out)
        XCTAssertEqual(result.framesWritten, 30)
        let facts = try await readFacts(out)
        XCTAssertEqual(facts.videoPTS.count, 30, "no extra frame at t = 0")
        let gaps = zip(facts.videoPTS, facts.videoPTS.dropFirst()).map { $1 - $0 }
        XCTAssertLessThan(gaps.max() ?? 0, 1.0 / 30 + 0.001, "no 1.5 s hole after the first frame")
        XCTAssertEqual(facts.contentStart, 0, accuracy: 0.001, "video-only offset is rebased to 0 (documented rule)")
        XCTAssertEqual(facts.videoTrackDuration, 1.0, accuracy: 0.05)
    }

    func testRelativeAudioVideoOffsetIsPreserved() async throws {
        // Audio starts at 0, video at 1.5 s: the 1.5 s relative offset must survive the conversion.
        let source = try await makeSource("avoffset.mov", audio: .aac) { $0.videoOffset = 1.5 }
        let sourceStart = try await readFacts(source).contentStart
        XCTAssertEqual(sourceStart, 1.5, accuracy: 0.001)
        let out = url("avoffset-out.mov")
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                                destination: out)
        XCTAssertEqual(result.framesWritten, 30)
        XCTAssertTrue(result.audioPassedThrough)
        let facts = try await readFacts(out)
        XCTAssertEqual(facts.contentStart, 1.5, accuracy: 0.05)
        XCTAssertEqual(facts.videoPTS.count, 30)
    }

    // MARK: - Audio

    func testAudioPassthroughPresentWithSameDuration() async throws {
        let source = try await makeSource(audio: .aac)
        let sourceFacts = try await readFacts(source)
        let sourceAudio = try XCTUnwrap(sourceFacts.audioDuration)
        for container in [OutputContainer.mov, .mp4] {
            let out = url("audio.\(container.rawValue)")
            let result = try await Pipeline.convert(
                url: source, recipe: Recipe(container: container, codec: .h264, audio: .passthrough), destination: out)
            XCTAssertTrue(result.audioPassedThrough)
            let facts = try await readFacts(out)
            XCTAssertEqual(facts.audioTrackCount, 1)
            XCTAssertEqual(facts.audioCodec, sourceFacts.audioCodec, "compressed copy, same codec")
            XCTAssertEqual(try XCTUnwrap(facts.audioDuration), sourceAudio, accuracy: 1024.0 / 48_000)
        }
    }

    func testAudioNoneDropsAudioDeliberately() async throws {
        let source = try await makeSource(audio: .aac)
        let out = url("noaudio.mov")
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .h264, audio: AudioMode.none), destination: out)
        XCTAssertFalse(result.audioPassedThrough)
        let noAudioFacts = try await readFacts(out)
        XCTAssertEqual(noAudioFacts.audioTrackCount, 0)
    }

    func testPassthroughWithoutAudioTrackReportsNoAudio() async throws {
        let source = try await makeSource()
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .passthrough), destination: url("v.mov"))
        XCTAssertFalse(result.audioPassedThrough, "nothing was copied")
    }

    func testPassthroughImpossibleForContainerIsTypedRefusal() async throws {
        // Measured: AVAssetWriter accepts LPCM in MP4 (ipcm, valid, decodable by ffmpeg),
        // so LPCM is NOT a refusal witness. canAdd(MP4) is false for IMA4 (also for
        // ulaw/alaw/mp3/QDM2/AMR), while MOV accepts it: that is the witness.
        let source = try await makeSource("ima4.mov", audio: .ima4)
        let before = listing(dir)
        await assertThrows(.audioPassthroughImpossible(format: "ima4", container: "mp4")) {
            _ = try await Pipeline.convert(
                url: source, recipe: Recipe(container: .mp4, codec: .h264, audio: .passthrough),
                destination: self.url("ima4.mp4"))
        }
        assertNoNewFiles(before)
        // Dropping it is a declared choice and works.
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mp4, codec: .h264, audio: AudioMode.none),
            destination: url("ima4-dropped.mp4"))
        XCTAssertFalse(result.audioPassedThrough)
        // And MOV can hold it as-is.
        let mov = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .passthrough),
            destination: url("ima4-kept.mov"))
        XCTAssertTrue(mov.audioPassedThrough)
    }

    func testLPCMPassesThroughIntoMP4BecauseTheWriterAcceptsIt() async throws {
        let source = try await makeSource("pcm.mov", audio: .pcm)
        let out = url("pcm.mp4")
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mp4, codec: .h264, audio: .passthrough), destination: out)
        XCTAssertTrue(result.audioPassedThrough)
        let facts = try await readFacts(out)
        XCTAssertEqual(facts.audioTrackCount, 1)
        // AVFoundation reads the writer's MP4 PCM entry (ffprobe: tag ipcm) back as lpcm.
        XCTAssertEqual(facts.audioCodec, "lpcm")
    }

    // MARK: - Source / destination safety

    func testDestinationEqualToSourceIsRefusedAndSourceIsUntouched() async throws {
        let source = try await makeSource()
        let original = try Data(contentsOf: source)
        let before = listing(dir)
        await assertThrows(.destinationIsSource(source.path)) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: source)
        }
        // Even with overwrite requested.
        await assertThrows(.destinationIsSource(source.path)) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: source, overwrite: true)
        }
        // Un-normalized spelling of the same path.
        let alias = dir.appendingPathComponent("sub/../source.mov")
        await assertThrows(.destinationIsSource(alias.path)) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: alias, overwrite: true)
        }
        // Symlink to the source.
        let link = url("link.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let beforeLink = listing(dir)
        await assertThrows(.destinationIsSource(link.path)) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: link, overwrite: true)
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(listing(dir), beforeLink)
        XCTAssertEqual((before + ["link.mov"]).sorted(), beforeLink)
    }

    func testSourceNamedLikeThePartFileIsNeverDeleted() async throws {
        let source = try await makeSource("x.part.mov")
        let original = try Data(contentsOf: source)
        await assertThrows(.destinationIsSource(source.path)) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: self.url("x.mov"))
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testExistingDestinationIsRefusedUnlessOverwriteIsExplicit() async throws {
        let source = try await makeSource()
        let dest = url("dest.mov")
        let sentinel = Data("precious".utf8)
        try sentinel.write(to: dest)
        let before = listing(dir)
        await assertThrows(.destinationExists(dest.path)) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: dest)
        }
        XCTAssertEqual(try Data(contentsOf: dest), sentinel)
        assertNoNewFiles(before)

        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                                destination: dest, overwrite: true)
        XCTAssertEqual(result.framesWritten, 30)
        XCTAssertNotEqual(try Data(contentsOf: dest), sentinel)
        let overwritten = try await readFacts(dest)
        XCTAssertEqual(overwritten.videoPTS.count, 30)
        assertNoNewFiles(before)
    }

    func testFailedOverwriteLeavesTheExistingFileUntouched() async throws {
        let source = try await makeSource()
        let dest = url("dest.mov")
        let sentinel = Data("precious".utf8)
        try sentinel.write(to: dest)
        let before = listing(dir)
        struct Boom: Error {}
        do {
            _ = try await Pipeline.run(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                       destination: dest, overwrite: true, progress: nil,
                                       hooks: PipelineHooks(onVideoSample: { if $0 == 3 { throw Boom() } }))
            XCTFail("must fail")
        } catch is Boom {}
        XCTAssertEqual(try Data(contentsOf: dest), sentinel)
        assertNoNewFiles(before)
    }

    // MARK: - Failure and cancel leave nothing

    func testForcedFailureMidEncodeLeavesNoFile() async throws {
        let source = try await makeSource(audio: .aac)
        let before = listing(dir)
        struct Boom: Error {}
        do {
            _ = try await Pipeline.run(url: source, recipe: Recipe(container: .mp4, codec: .h264),
                                       destination: url("fail.mp4"), overwrite: false, progress: nil,
                                       hooks: PipelineHooks(onVideoSample: { if $0 == 10 { throw Boom() } }))
            XCTFail("must fail")
        } catch is Boom {}
        assertNoNewFiles(before)
    }

    func testFailureAfterFinishWritingLeavesNoFile() async throws {
        let source = try await makeSource()
        let before = listing(dir)
        struct Boom: Error {}
        do {
            _ = try await Pipeline.run(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                       destination: url("late.mov"), overwrite: false, progress: nil,
                                       hooks: PipelineHooks(afterFinish: { throw Boom() }))
            XCTFail("must fail")
        } catch is Boom {}
        assertNoNewFiles(before)
    }

    func testCancelMidEncodeLeavesNoFileAndNoPart() async throws {
        let source = try await makeSource(frames: 150, audio: .aac)
        let before = listing(dir)
        for attempt in 0..<3 {
            final class Box: @unchecked Sendable { var task: Task<ConvertResult, Error>? }
            let box = Box()
            let destination = url("cancel-\(attempt).mov")
            let task = Task {
                try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: destination) { _ in box.task?.cancel() }
            }
            box.task = task
            do {
                _ = try await task.value
                XCTFail("must be cancelled")
            } catch PipelineError.cancelled {
                // expected
            }
            assertNoNewFiles(before)
        }
    }

    func testProgressIsMonotonicAndEndsAtOne() async throws {
        let source = try await makeSource(frames: 60)
        final class Collector: @unchecked Sendable {
            private let lock = NSLock(); private var v: [Double] = []
            func add(_ x: Double) { lock.lock(); v.append(x); lock.unlock() }
            var values: [Double] { lock.lock(); defer { lock.unlock() }; return v }
        }
        let collector = Collector()
        _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                       destination: url("p.mov")) { collector.add($0) }
        let values = collector.values
        XCTAssertGreaterThan(values.count, 2)
        XCTAssertEqual(values, values.sorted())
        XCTAssertEqual(values.last, 1.0)
        XCTAssertTrue(values.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    func testTruncatedSourceFailsReaderAndLeavesNothing() async throws {
        let full = url("full.mov")
        var spec = ClipSpec()
        spec.frames = 120
        spec.optimizeForNetwork = true // moov first: the file opens, the media data is cut short
        try await makeClip(at: full, spec)
        let data = try Data(contentsOf: full)
        let cut = url("cut.mov")
        try data.prefix(data.count / 2).write(to: cut)
        try FileManager.default.removeItem(at: full)
        let before = listing(dir)
        do {
            _ = try await Pipeline.convert(url: cut, recipe: Recipe(container: .mov, codec: .proRes422HQ),
                                           destination: url("cut-out.mov"))
            XCTFail("a truncated source must not convert")
        } catch is PipelineError {
            // reader failure surfaced as a typed error
        } catch is ProbeError {
            // refused already at probe: also typed
        }
        assertNoNewFiles(before)
    }

    // MARK: - Recipe honesty

    func testConformFPSIsRefusedNotIgnored() async throws {
        let source = try await makeSource()
        let before = listing(dir)
        // E3 implements conform for the eight standard rates (24 is one of them); any other value stays refused.
        await assertThrows(.conformUnsupported(29)) {
            _ = try await Pipeline.convert(url: source,
                                           recipe: Recipe(container: .mov, codec: .h264, conformFPS: 29),
                                           destination: self.url("c.mov"))
        }
        assertNoNewFiles(before)
    }

    // MARK: - Color tags

    func testSourceTagsRoundTripAndRangeIsVerified() async throws {
        let source = try await makeSource()
        for codec in [OutputCodec.proRes422HQ, .h264, .hevc] {
            let out = url("tags-\(codec.rawValue).mov")
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: codec), destination: out)
            let tags = try await readFacts(out).tags
            XCTAssertEqual(tags.primaries, tags709.primaries, "\(codec)")
            XCTAssertEqual(tags.transfer, tags709.transfer, "\(codec)")
            XCTAssertEqual(tags.matrix, tags709.matrix, "\(codec)")
            XCTAssertEqual(tags.range, "video", "\(codec)")
        }
    }

    func testPartialOverrideChangesOnlyThatField() async throws {
        let source = try await makeSource()
        let recipe = Recipe(container: .mov, codec: .h264,
                            colorTags: ColorTags(matrix: AVVideoYCbCrMatrix_ITU_R_601_4))
        let out = url("partial.mov")
        _ = try await Pipeline.convert(url: source, recipe: recipe, destination: out)
        let tags = try await readFacts(out).tags
        XCTAssertEqual(tags.primaries, tags709.primaries, "kept from the source")
        XCTAssertEqual(tags.transfer, tags709.transfer, "kept from the source")
        XCTAssertEqual(tags.matrix, AVVideoYCbCrMatrix_ITU_R_601_4, "overridden")
    }

    func testExplicitFullTagsOnUntaggedSource() async throws {
        let source = try await makeSource("untagged.mov") { $0.tags = nil }
        let report = try await Pipeline.probe(source)
        XCTAssertNil(report.primaries)
        XCTAssertNil(report.transfer)
        XCTAssertNil(report.matrix)

        // Silent recipe + untagged source: refused (AVFoundation would invent tags).
        let before = listing(dir)
        await assertThrows(.colorTagsIncomplete(missing: ["primaries", "transfer", "matrix"])) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264),
                                           destination: self.url("u.mov"))
        }
        // Partial declaration on an untagged source: the unknown rest is named.
        await assertThrows(.colorTagsIncomplete(missing: ["transfer", "matrix"])) {
            _ = try await Pipeline.convert(
                url: source,
                recipe: Recipe(container: .mov, codec: .h264, colorTags: ColorTags(primaries: tags709.primaries)),
                destination: self.url("u.mov"))
        }
        assertNoNewFiles(before)

        // Fully declared: written and verified.
        let out = url("declared.mov")
        _ = try await Pipeline.convert(
            url: source,
            recipe: Recipe(container: .mov, codec: .h264,
                           colorTags: ColorTags(primaries: tags709.primaries, transfer: tags709.transfer,
                                                matrix: tags709.matrix)),
            destination: out)
        let declaredFacts = try await readFacts(out)
        XCTAssertEqual(declaredFacts.tags.primaries, tags709.primaries)
    }

    // MARK: - Assumed BT.709 (R2)

    func testUntaggedHDSourceAssumesBT709() async throws {
        let source = try await makeSource("untagged720.mov") {
            $0.tags = nil; $0.width = 1280; $0.height = 720
        }
        let report = try await Pipeline.probe(source)
        XCTAssertEqual(report.assumedColorFields, ["primaries", "transfer", "matrix"])
        let out = url("out.mov")
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264),
                                                destination: out)
        XCTAssertEqual(result.assumedColorFields, ["primaries", "transfer", "matrix"])
        let tags = try await readFacts(out).tags
        XCTAssertEqual(tags.primaries, tags709.primaries)
        XCTAssertEqual(tags.transfer, tags709.transfer)
        XCTAssertEqual(tags.matrix, tags709.matrix)
    }

    func testMatrixOnlyTaggedHDSourceAssumesTheRest() async throws {
        let source = try await makeSource("matrix-only.mov") {
            $0.tags = (nil, nil, tags709.matrix); $0.width = 1280; $0.height = 720
        }
        let out = url("out.mov")
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264),
                                                destination: out)
        XCTAssertEqual(result.assumedColorFields, ["primaries", "transfer"])
        let tags = try await readFacts(out).tags
        XCTAssertEqual(tags.matrix, tags709.matrix, "source matrix kept")
        XCTAssertEqual(tags.primaries, tags709.primaries, "assumed")
        XCTAssertEqual(tags.transfer, tags709.transfer, "assumed")
    }

    func testDeclaredPrimariesOnUntaggedHDSourceIsNotAssumed() async throws {
        let source = try await makeSource("untagged720-declared.mov") {
            $0.tags = nil; $0.width = 1280; $0.height = 720
        }
        let out = url("out.mov")
        let result = try await Pipeline.convert(
            url: source,
            recipe: Recipe(container: .mov, codec: .h264,
                           colorTags: ColorTags(primaries: tags709.primaries)),
            destination: out)
        XCTAssertEqual(result.assumedColorFields, ["transfer", "matrix"])
        let tags = try await readFacts(out).tags
        XCTAssertEqual(tags.primaries, tags709.primaries, "declared primaries carried")
    }

    func testUntaggedSDSourceStillRefused() async throws {
        let source = try await makeSource("untagged-sd.mov") {
            $0.tags = nil; $0.width = 640; $0.height = 360
        }
        let before = listing(dir)
        await assertThrows(.colorTagsIncomplete(missing: ["primaries", "transfer", "matrix"])) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264),
                                           destination: self.url("out.mov"))
        }
        assertNoNewFiles(before)
    }

    func testFullyTaggedSourceAssumesNothing() async throws {
        let source = try await makeSource()
        let report = try await Pipeline.probe(source)
        XCTAssertEqual(report.assumedColorFields, [])
        let out = url("out.mov")
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264),
                                                destination: out)
        XCTAssertEqual(result.assumedColorFields, [])
    }

    func testRangeIsDerivedFromPixelFormatAndConflictsAreRefused() async throws {
        let source = try await makeSource()
        let before = listing(dir)
        await assertThrows(.colorRangeConflict(requested: "full", produced: "video")) {
            _ = try await Pipeline.convert(
                url: source, recipe: Recipe(container: .mov, codec: .h264, colorTags: ColorTags(range: "full")),
                destination: self.url("r.mov"))
        }
        assertNoNewFiles(before)
        let out = url("r-ok.mov")
        _ = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .h264, colorTags: ColorTags(range: "video")),
            destination: out)
        let rangeFacts = try await readFacts(out)
        XCTAssertEqual(rangeFacts.tags.range, "video")
    }

    func testManyConcurrentProbesDoNotStarveThePool() async throws {
        let source = try await makeSource(frames: 8)
        let src = source
        let start = Date()
        try await withThrowingTaskGroup(of: ProbeReport.self) { group in
            for _ in 0..<64 {
                group.addTask { try await Pipeline.probe(src) }
            }
            var reports: [ProbeReport] = []
            for try await report in group { reports.append(report) }
            XCTAssertEqual(reports.count, 64)
            guard let first = reports.first else { return }
            for r in reports {
                XCTAssertEqual(r.frameCount, first.frameCount)
                XCTAssertEqual(r.isVFR, first.isVFR)
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 30, "64 concurrent probes must finish well under 30 s")
    }
}

import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
@testable import QMECore

/// E3: trims, VFR → CFR conform, AAC transcode, video remux, sync witness.
final class E3Tests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-e3-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    private func assertThrows(_ expected: PipelineError, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () async throws -> Void) async {
        let before = listing(dir)
        do {
            try await body()
            XCTFail("expected \(expected), but it succeeded", file: file, line: line)
        } catch let error as PipelineError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("expected \(expected), got \(error)", file: file, line: line)
        }
        XCTAssertEqual(listing(dir), before, "directory must be unchanged (no output, no .part)", file: file, line: line)
    }

    /// Debug aid: set E3_KEEP_DIR to keep a copy of a file for ffprobe.
    private func keep(_ file: URL) {
        guard let target = ProcessInfo.processInfo.environment["E3_KEEP_DIR"] else { return }
        let to = URL(fileURLWithPath: target).appendingPathComponent(file.lastPathComponent)
        try? FileManager.default.removeItem(at: to)
        try? FileManager.default.copyItem(at: file, to: to)
    }

    private func exact(_ value: Int64, _ scale: Int32) -> CMTime { CMTime(value: value, timescale: scale) }

    // MARK: - Pure timeline rules

    func testConformRatesAreExactRationals() {
        let table: [(Double, Int32, Int32)] = [(23.976, 24000, 1001), (24, 24, 1), (25, 25, 1), (29.97, 30000, 1001),
                                               (30, 30, 1), (50, 50, 1), (59.94, 60000, 1001), (60, 60, 1)]
        for (fps, num, den) in table {
            XCTAssertEqual(ConformRate(fps: fps), ConformRate(num: num, den: den), "\(fps)")
        }
        for bad in [0.0, 12, 23, 29, 48, 59, 61, 120, .nan, .infinity, -30] {
            XCTAssertNil(ConformRate(fps: bad), "\(bad)")
        }
        XCTAssertEqual(ConformRate(fps: 25)!.frameCount(length: exact(3, 1)), 75)
        XCTAssertEqual(ConformRate(fps: 30)!.frameCount(length: exact(10, 30)), 10)
        XCTAssertEqual(ConformRate(fps: 30)!.frameCount(length: exact(11, 300)), 2, "0.0367 s * 30 = 1.1 → 2 instants")
        XCTAssertEqual(ConformRate(fps: 29.97)!.frameCount(length: exact(1001, 30000)), 1)
        XCTAssertEqual(ConformRate(fps: 23.976)!.mediaTimeScale, 24000)
        XCTAssertEqual(ConformRate(fps: 25)!.mediaTimeScale, 600)
    }

    func testRecipeCodableKeepsOldRecipesAndRoundTripsNewFields() throws {
        let legacy = #"{"container":"mov","codec":"hevc","audio":"passthrough","colorTags":{}}"#
        let old = try JSONDecoder().decode(Recipe.self, from: Data(legacy.utf8))
        XCTAssertEqual(old.audio, .passthrough)
        XCTAssertNil(old.trim)
        XCTAssertFalse(old.copyVideo)
        let none = try JSONDecoder().decode(Recipe.self, from: Data(#"{"container":"mp4","codec":"h264","audio":"none","colorTags":{}}"#.utf8))
        XCTAssertEqual(none.audio, AudioMode.none)

        var r = Recipe(container: .mp4, codec: .hevc, audio: .aac(bitrate: 256_000), conformFPS: 29.97,
                       trim: Trim(start: exact(1001, 30000), duration: exact(5, 2)), copyVideo: false)
        r.copyVideo = true
        let data = try JSONEncoder().encode(r)
        XCTAssertEqual(try JSONDecoder().decode(Recipe.self, from: data), r)
        XCTAssertEqual(AudioMode(rawValue: "aac:192000"), .aac(bitrate: 192_000))
        XCTAssertNil(AudioMode(rawValue: "aac:x"))
        XCTAssertNil(AudioMode(rawValue: "aac:0"))
    }

    /// The conform rule on exact times, against an independent integer oracle.
    func testConformMappingMatchesAnIntegerOracleAndCountsDuplicatesAndDrops() throws {
        // 23.976 → 25 on exact times.
        let source = (0..<48).map { exact(Int64($0) * 1001, 24000) }
        let length = exact(48 * 1001, 24000)
        let rate = ConformRate(fps: 25)!
        let mapping = conformMapping(frames: source, rate: rate, origin: .zero, windowLength: length)
        XCTAssertEqual(mapping.count, rate.frameCount(length: length))
        for (k, j) in mapping.enumerated() {
            // midpoint rule: j*1001/24000 <= (k+1/2)/25  <=>  j*1001*50 <= (2k+1)*24000
            let want = (0..<48).last { $0 * 1001 * 50 <= (2 * k + 1) * 24000 }!
            XCTAssertEqual(j, want, "k=\(k)")
        }
        let used = Set(mapping).count
        e3Measure("conform 23.976->25 (48 frames)", "outputs=\(mapping.count) duplicated=\(mapping.count - used) dropped=\(48 - used)")
    }

    // MARK: - Trim

    /// Source of 90 frames (3 s), H.264 with B-frames and AAC audio.
    private func makeGOPSource(_ name: String, container: AVFileType = .mov) async throws -> URL {
        var spec = TimedClipSpec.cfr(count: 90, num: 30, den: 1)
        spec.reorder = true
        spec.keyInterval = 30
        spec.fileType = container
        spec.audio = TimedAudio(rate: 48_000, channels: 1, seconds: 3.1, aac: true)
        let u = url(name)
        try await makeTimedClip(at: u, spec)
        return u
    }

    func testTrimIsFrameAccurateMidGOPInBothContainersWithPassthroughAudio() async throws {
        for (label, container) in [("mov", OutputContainer.mov), ("mp4", OutputContainer.mp4)] {
            let source = try await makeGOPSource("gop-\(label).\(label)", container: container.fileType)
            // Frames 16 … 60 (45 frames): both cuts are mid-GOP (key frames at 0, 30, 60 at best).
            let trim = Trim(start: exact(16, 30), duration: exact(45, 30))
            let out = url("trim-\(label).\(label)")
            let result = try await Pipeline.convert(
                url: source, recipe: Recipe(container: container, codec: .h264, audio: .passthrough, trim: trim), destination: out)
            XCTAssertEqual(result.framesWritten, 45)
            let frames = try await decodedFrames(out)
            XCTAssertEqual(frames.count, 45)
            XCTAssertEqual(CMTimeCompare(frames.first!.pts, .zero), 0, "output timeline starts at 0")
            XCTAssertEqual(CMTimeCompare(frames.last!.pts, exact(44, 30)), 0, "last PTS = 44/30")
            // Source spacing preserved exactly.
            for (i, f) in frames.enumerated() { XCTAssertEqual(CMTimeCompare(f.pts, exact(Int64(i), 30)), 0, "frame \(i)") }
            // And they are the right pictures: 16 … 60.
            XCTAssertEqual(frameIndex(forLevel: frames.first!.level, among: 90), 16)
            XCTAssertEqual(frameIndex(forLevel: frames.last!.level, among: 90), 60)

            // Audio: passthrough, 1.5 s = 72000 frames within one sample.
            let audio = try await decodedAudio(out)
            XCTAssertEqual(audio.codec, "aac ")
            XCTAssertLessThanOrEqual(abs(audio.frames - 72_000), 1)
            e3Measure("trim \(label) passthrough audio", "start=16/30 dur=45/30 videoFrames=\(frames.count) firstPTS=\(frames.first!.pts.seconds) lastPTS=\(frames.last!.pts.seconds) audioFrames=\(audio.frames) expected=72000")
        }
    }

    func testTrimWithAACTranscodeIsSampleAccurate() async throws {
        let source = try await makeGOPSource("gop-aac.mov")
        let out = url("trim-aac.mov")
        let result = try await Pipeline.convert(
            url: source,
            recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 128_000),
                           trim: Trim(start: exact(16, 30), duration: exact(45, 30))),
            destination: out)
        XCTAssertTrue(result.audioTranscoded)
        XCTAssertFalse(result.audioPassedThrough)
        let audio = try await decodedAudio(out)
        XCTAssertEqual(audio.codec, "aac ")
        XCTAssertLessThanOrEqual(abs(audio.frames - 72_000), 1)
        e3Measure("trim mov AAC transcode audio", "audioFrames=\(audio.frames) expected=72000")
    }

    func testTrimWithNonAlignedStartRebasesToTheWindowStart() async throws {
        let source = try await makeGOPSource("gop-na.mov")
        // 0.51 s lies between frame 15 (0.5) and 16 (0.5333): the first kept frame is 16, at 0.0233 in the output.
        let out = url("trim-na.mov")
        _ = try await Pipeline.convert(
            url: source,
            recipe: Recipe(container: .mov, codec: .h264, trim: Trim(start: exact(51, 100), duration: exact(1, 1))),
            destination: out)
        keep(out); keep(source)
        let frames = try await decodedFrames(out)
        // [0.51, 1.51): frames 16 … 45 (30 frames).
        XCTAssertEqual(frames.count, 30)
        XCTAssertEqual(CMTimeCompare(frames.first!.pts, exact(14, 600)), 0, "16/30 - 0.51 = 14/600")
        XCTAssertEqual(frameIndex(forLevel: frames.first!.level, among: 90), 16)
        XCTAssertEqual(frameIndex(forLevel: frames.last!.level, among: 90), 45)
    }

    func testTrimClampsToTheSourceEnd() async throws {
        let source = try await makeGOPSource("gop-clamp.mov")
        let out = url("trim-clamp.mov")
        let result = try await Pipeline.convert(
            url: source,
            recipe: Recipe(container: .mov, codec: .h264, trim: Trim(start: exact(2, 1), duration: exact(60, 1))),
            destination: out)
        XCTAssertEqual(result.framesWritten, 30, "frames 60 … 89")
    }

    func testTrimRefusalsAreTypedAndLeaveTheDirectoryUntouched() async throws {
        let source = try await makeGOPSource("gop-refuse.mov")
        let out = url("never.mov")
        func recipe(_ t: Trim) -> Recipe { Recipe(container: .mov, codec: .h264, trim: t) }
        await assertThrows(.trimDurationInvalid(0)) {
            _ = try await Pipeline.convert(url: source, recipe: recipe(Trim(start: .zero, duration: exact(0, 1))), destination: out)
        }
        await assertThrows(.trimDurationInvalid(-1)) {
            _ = try await Pipeline.convert(url: source, recipe: recipe(Trim(start: .zero, duration: exact(-1, 1))), destination: out)
        }
        await assertThrows(.trimInvalid("start -1.0 s is negative")) {
            _ = try await Pipeline.convert(url: source, recipe: recipe(Trim(start: exact(-1, 1), duration: exact(1, 1))), destination: out)
        }
        await assertThrows(.trimInvalid("start and duration must be finite times")) {
            _ = try await Pipeline.convert(url: source, recipe: recipe(Trim(start: .invalid, duration: exact(1, 1))), destination: out)
        }
        let report = try await Pipeline.probe(source)
        await assertThrows(.trimStartBeyondSource(start: 3, sourceDuration: report.duration)) {
            _ = try await Pipeline.convert(url: source, recipe: recipe(Trim(start: exact(3, 1), duration: exact(1, 1))), destination: out)
        }
        // [0.51, 0.52) lies between two frames.
        await assertThrows(.trimYieldsNoFrames) {
            _ = try await Pipeline.convert(url: source, recipe: recipe(Trim(start: exact(51, 100), duration: exact(1, 100))), destination: out)
        }
    }

    // MARK: - Conform

    private func conformOracle(frames: [CMTime], rate: ConformRate, length: CMTime) -> (mapping: [Int], duplicated: Int, dropped: Int) {
        // Independent of the engine's code: integer cross-multiplication on (value, timescale).
        let total = rate.frameCount(length: length)
        var mapping: [Int] = []
        for k in 0..<total {
            // frame j starts at or before the frame's middle (k+1/2)*den/num  <=>  2 * v_j * num <= (2k+1) * den * ts_j
            let j = frames.indices.last { 2 * Int64(frames[$0].value) * Int64(rate.num) <= Int64(2 * k + 1) * Int64(rate.den) * Int64(frames[$0].timescale) } ?? 0
            mapping.append(j)
        }
        let used = Set(mapping).count
        return (mapping, mapping.count - used, frames.count - used)
    }

    func testConform23976To25ShowsTheRightSourceFramesWithExactTimes() async throws {
        let spec = TimedClipSpec.cfr(count: 48, num: 24000, den: 1001)
        let source = url("c24.mov")
        try await makeTimedClip(at: source, spec)
        let out = url("c24-25.mov")
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .none, conformFPS: 25), destination: out)
        let oracle = conformOracle(frames: spec.pts, rate: ConformRate(fps: 25)!, length: spec.end)
        XCTAssertEqual(result.framesWritten, oracle.mapping.count)
        XCTAssertEqual(result.conformDuplicated, oracle.duplicated)
        XCTAssertEqual(result.conformDropped, oracle.dropped)
        let frames = try await decodedFrames(out)
        XCTAssertEqual(frames.count, oracle.mapping.count)
        for (k, f) in frames.enumerated() {
            XCTAssertEqual(CMTimeCompare(f.pts, exact(Int64(k), 25)), 0, "PTS \(k)")
            XCTAssertEqual(frameIndex(forLevel: f.level, among: 48), oracle.mapping[k], "shows source frame \(oracle.mapping[k]) at k=\(k)")
        }
        e3Measure("conform 23.976->25 pipeline", "outputs=\(result.framesWritten) duplicated=\(result.conformDuplicated) dropped=\(result.conformDropped)")
    }

    func testConformVFRTo30WithTheBypassPathAndAudio() async throws {
        var spec = TimedClipSpec.vfr(count: 70)
        spec.audio = TimedAudio(rate: 48_000, channels: 1, seconds: spec.end.seconds, aac: true)
        let source = url("vfr.mov")
        try await makeTimedClip(at: source, spec)
        let out = url("vfr-30.mov")
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .passthrough, conformFPS: 30), destination: out)
        let oracle = conformOracle(frames: spec.pts, rate: ConformRate(fps: 30)!, length: spec.end)
        XCTAssertEqual(result.framesWritten, oracle.mapping.count)
        XCTAssertEqual(result.conformDuplicated, oracle.duplicated)
        XCTAssertEqual(result.conformDropped, oracle.dropped)
        XCTAssertEqual(oracle.dropped, 0)
        XCTAssertEqual(oracle.duplicated, 10, "every 7th frame lasts two output frames: 70/7 = 10")
        let frames = try await decodedFrames(out)
        for (k, f) in frames.enumerated() {
            XCTAssertEqual(CMTimeCompare(f.pts, exact(Int64(k), 30)), 0)
            XCTAssertEqual(frameIndex(forLevel: f.level, among: 70), oracle.mapping[k])
        }
        XCTAssertTrue(result.audioPassedThrough)
        e3Measure("conform VFR->30 (70 frames)", "outputs=\(result.framesWritten) duplicated=\(result.conformDuplicated) dropped=\(result.conformDropped)")
    }

    func testConformEveryRateWritesExactInstants() async throws {
        let spec = TimedClipSpec.vfr(count: 40)
        let source = url("rates.mov")
        try await makeTimedClip(at: source, spec)
        for fps in [23.976, 24, 25, 29.97, 30, 50, 59.94, 60] {
            let rate = ConformRate(fps: fps)!
            let out = url("rates-\(fps).mov")
            let result = try await Pipeline.convert(
                url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ, conformFPS: fps), destination: out)
            XCTAssertEqual(result.framesWritten, rate.frameCount(length: spec.end), "\(fps)")
            let frames = try await decodedFrames(out)
            for (k, f) in frames.enumerated() {
                XCTAssertEqual(CMTimeCompare(f.pts, rate.instant(k)), 0, "\(fps) frame \(k)")
            }
        }
    }

    func testConformWorksTogetherWithTheE2ChainAndATrim() async throws {
        let spec = TimedClipSpec.vfr(count: 70)
        let source = url("chain.mov")
        try await makeTimedClip(at: source, spec)
        let out = url("chain-out.mov")
        // Window [280/600, +1 s) scaled to 80x48 through the Metal chain.
        let trim = Trim(start: exact(280, 600), duration: exact(1, 1))
        let result = try await Pipeline.convert(
            url: source,
            recipe: Recipe(container: .mov, codec: .proRes422HQ, conformFPS: 25, size: OutputSize(width: 80, height: 48), trim: trim),
            destination: out)
        XCTAssertEqual(result.framesWritten, 25)
        let frames = try await decodedFrames(out)
        XCTAssertEqual(frames.count, 25)
        for (k, f) in frames.enumerated() { XCTAssertEqual(CMTimeCompare(f.pts, exact(Int64(k), 25)), 0) }
        let facts = try await readFacts(out)
        XCTAssertEqual(facts.contentStart, 0, accuracy: 1e-9)
    }

    func testConformUnsupportedRateIsRefused() async throws {
        let source = url("c-refuse.mov")
        try await makeTimedClip(at: source, TimedClipSpec.cfr(count: 10, num: 30, den: 1))
        await assertThrows(.conformUnsupported(29)) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264, conformFPS: 29),
                                           destination: url("never.mov"))
        }
    }

    // MARK: - AAC transcode

    func testAACTranscodeKeepsChannelsRateAndLayoutAndScalesBitrate() async throws {
        let cases: [(channels: Int, rate: Int, expectedRate: Double)] = [(1, 48_000, 48_000), (2, 44_100, 44_100), (6, 48_000, 48_000), (8, 48_000, 48_000), (2, 32_000, 48_000)]
        for c in cases {
            var spec = TimedClipSpec.cfr(count: 30, num: 30, den: 1)
            spec.audio = TimedAudio(rate: c.rate, channels: c.channels, seconds: 1.0)
            let source = url("aac-\(c.channels)-\(c.rate).mov")
            try await makeTimedClip(at: source, spec)
            let out = url("aac-out-\(c.channels)-\(c.rate).mov")
            let result = try await Pipeline.convert(
                url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 192_000)), destination: out)
            XCTAssertTrue(result.audioTranscoded)
            let audio = try await decodedAudio(out)
            XCTAssertEqual(audio.codec, "aac ")
            XCTAssertEqual(audio.channels, c.channels)
            XCTAssertEqual(audio.rate, c.expectedRate)
            // Length: one second at the output rate, within one sample (resampled sources included).
            XCTAssertLessThanOrEqual(abs(Double(audio.frames) - c.expectedRate), 1, "\(c)")
            // The bitrate rule, per stereo pair scaled by channels, on the plan the pipeline builds.
            let plans = try await AudioPlanner.plan(asset: AVURLAsset(url: source), mode: .aac(bitrate: 192_000))
            XCTAssertEqual(plans.first?.aac?.bitrate, 192_000 * c.channels / 2)
            XCTAssertEqual(plans.first?.aac?.sampleRate, c.expectedRate)
            XCTAssertEqual(plans.first?.aac?.channels, c.channels)
            e3Measure("aac \(c.channels)ch \(c.rate)Hz", "outRate=\(audio.rate) outChannels=\(audio.channels) frames=\(audio.frames) encoderBitrate=\(plans.first?.aac?.bitrate ?? 0)")
        }
    }

    /// A resampling AVAssetReader drops its converter tail (32 → 48 kHz: 25 frames short, constant); the
    /// encoder input resamples instead. Whole file and trimmed, several source rates: exact length.
    func testResampledAACHasTheExactLengthWholeAndTrimmed() async throws {
        for rate in [32_000, 22_050, 96_000, 8_000] {
            var spec = TimedClipSpec.cfr(count: 90, num: 30, den: 1)
            spec.audio = TimedAudio(rate: rate, channels: 2, seconds: 3.0)
            let source = url("rs-\(rate).mov")
            try await makeTimedClip(at: source, spec)
            let whole = url("rs-\(rate)-whole.mov")
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 128_000)), destination: whole)
            let a = try await decodedAudio(whole)
            let trimmed = url("rs-\(rate)-trim.mov")
            _ = try await Pipeline.convert(
                url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 128_000), trim: Trim(start: exact(16, 30), duration: exact(45, 30))),
                destination: trimmed)
            let t = try await decodedAudio(trimmed)
            e3Measure("resampled AAC \(rate)->48000", "whole=\(a.frames) (expected 144000) trimmed=\(t.frames) (expected 72000)")
            XCTAssertEqual(a.rate, 48_000)
            XCTAssertLessThanOrEqual(abs(a.frames - 144_000), 1, "\(rate) whole")
            XCTAssertLessThanOrEqual(abs(t.frames - 72_000), 1, "\(rate) trimmed")
        }
    }

    /// 5.1 as written by most tools is "L R C LFE Ls Rs"; the AAC encoder only takes "C L R Ls Rs LFE".
    /// The channels must be re-ordered, not just relabelled: each speaker keeps its signal.
    func testAAC51KeepsEverySpeakerOnItsOwnChannel() async throws {
        var spec = TimedClipSpec.cfr(count: 30, num: 30, den: 1)
        spec.audio = TimedAudio(rate: 48_000, channels: 6, seconds: 1.0)
        let source = url("order-src.mov")
        try await makeTimedClip(at: source, spec)
        let out = url("order-out.mov")
        _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 128_000)), destination: out)

        func layoutLabels(_ url: URL) async throws -> [AudioChannelLabel] {
            let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first!
            let fd = try await track.load(.formatDescriptions).first!
            var size = 0
            let pointer = CMAudioFormatDescriptionGetChannelLayout(fd, sizeOut: &size)!
            return AudioPlanner.labels(of: Data(bytes: pointer, count: size))!
        }
        let sourceLabels = try await layoutLabels(source)
        let outLabels = try await layoutLabels(out)
        XCTAssertEqual(sourceLabels.sorted(), outLabels.sorted(), "same speaker set")
        XCTAssertNotEqual(sourceLabels, outLabels, "the AAC-native order differs from the source's")

        // Decode the output: channel i must carry the tone of the SOURCE channel with the same label (220 Hz × (index + 1)).
        let asset = AVURLAsset(url: out)
        let track = try await asset.loadTracks(withMediaType: .audio).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        reader.add(output)
        reader.startReading()
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / 4)
            chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            samples += chunk
        }
        func power(channel: Int, frequency: Double) -> Double {
            var re = 0.0, im = 0.0
            let frames = samples.count / 6
            for n in 2_000..<min(frames, 40_000) {
                let x = Double(samples[n * 6 + channel])
                re += x * cos(2 * .pi * frequency * Double(n) / 48_000)
                im += x * sin(2 * .pi * frequency * Double(n) / 48_000)
            }
            return re * re + im * im
        }
        // (The encoder low-passes the LFE channel at ~120 Hz, so its 880 Hz tone is not a witness.)
        for (outIndex, label) in outLabels.enumerated() where label != kAudioChannelLabel_LFEScreen {
            let sourceIndex = sourceLabels.firstIndex(of: label)!
            let powers = (0..<6).map { power(channel: outIndex, frequency: 220 * Double($0 + 1)) }
            XCTAssertEqual(powers.firstIndex(of: powers.max()!), sourceIndex, "output channel \(outIndex) (label \(label)) carries source channel \(sourceIndex)")
        }
        e3Measure("aac 5.1 channel order", "sourceLabels=\(sourceLabels) outLabels=\(outLabels)")
    }

    func testAACRefusals() async throws {
        var spec = TimedClipSpec.cfr(count: 10, num: 30, den: 1)
        spec.audio = TimedAudio(rate: 48_000, channels: 1, seconds: 0.3)
        let mono = url("mono.mov")
        try await makeTimedClip(at: mono, spec)
        // 1_000_000_000 per pair on one channel = 500_000_000.
        await assertThrows(.audioBitrateUnsupported(bitrate: 500_000_000, channels: 1)) {
            _ = try await Pipeline.convert(url: mono, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 1_000_000_000)),
                                           destination: url("never.mov"))
        }
        await assertThrows(.audioBitrateUnsupported(bitrate: 0, channels: 1)) {
            _ = try await Pipeline.convert(url: mono, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 0)),
                                           destination: url("never.mov"))
        }
        // 10 channels: more than AAC-LC takes here.
        spec.audio = TimedAudio(rate: 48_000, channels: 10, seconds: 0.3)
        let wide = url("wide.mov")
        try await makeTimedClip(at: wide, spec)
        await assertThrows(.audioChannelsUnsupported(channels: 10)) {
            _ = try await Pipeline.convert(url: wide, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 128_000)),
                                           destination: url("never.mov"))
        }
        // A format the reader cannot decode.
        spec.audio = TimedAudio(rate: 48_000, channels: 2, seconds: 0.3, bogusFourCC: "zzzz")
        let bogus = url("bogus.mov")
        try await makeTimedClip(at: bogus, spec)
        await assertThrows(.audioTranscodeUnsupported(format: "zzzz")) {
            _ = try await Pipeline.convert(url: bogus, recipe: Recipe(container: .mov, codec: .h264, audio: .aac(bitrate: 128_000)),
                                           destination: url("never.mov"))
        }
    }

    // MARK: - Other audio formats under a trim

    func testTrimOfOtherPassthroughAudioFormatsIsSampleAccurateOrRefused() async throws {
        for (label, audio) in [("pcm", TimedAudio(rate: 48_000, channels: 2, seconds: 3.1)),
                               ("ima4", TimedAudio(rate: 48_000, channels: 1, seconds: 3.1, ima4: true))] {
            var spec = TimedClipSpec.cfr(count: 90, num: 30, den: 1)
            spec.audio = audio
            let source = url("fmt-\(label).mov")
            try await makeTimedClip(at: source, spec)
            let out = url("fmt-\(label)-out.mov")
            do {
                _ = try await Pipeline.convert(
                    url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .passthrough,
                                                trim: Trim(start: exact(1, 100) , duration: exact(13, 10))), destination: out)
                let decoded = try await decodedAudio(out)
                e3Measure("trim passthrough \(label)", "audioFrames=\(decoded.frames) expected=\(Int(1.3 * 48_000))")
                XCTAssertLessThanOrEqual(abs(decoded.frames - Int(1.3 * 48_000)), 1)
            } catch let error as PipelineError {
                e3Measure("trim passthrough \(label)", "refused: \(error)")
                guard case .audioTrimRequiresTranscode = error else { return XCTFail("\(error)") }
                XCTAssertEqual(listing(dir).filter { $0.hasPrefix("fmt-\(label)-out") }, [], "nothing written")
            }
        }
    }

    func testAudioTrimVerificationRefusesWhenTheLengthIsNotSampleAccurate() async throws {
        let source = try await makeGOPSource("skew.mov")
        var hooks = PipelineHooks()
        hooks.audioFrameSkew = 5
        let recipe = Recipe(container: .mov, codec: .h264, audio: .passthrough, trim: Trim(start: exact(16, 30), duration: exact(45, 30)))
        await assertThrows(.audioTrimRequiresTranscode(format: "aac ")) {
            _ = try await Pipeline.run(url: source, recipe: recipe, destination: url("never.mov"), overwrite: false, progress: nil, hooks: hooks)
        }
        var aacRecipe = recipe
        aacRecipe.audio = .aac(bitrate: 128_000)
        let before = listing(dir)
        do {
            _ = try await Pipeline.run(url: source, recipe: aacRecipe, destination: url("never.mov"), overwrite: false, progress: nil, hooks: hooks)
            XCTFail("expected audioMismatch")
        } catch PipelineError.audioMismatch {
        }
        XCTAssertEqual(listing(dir), before)
    }

    /// The two verification refusals that need a damaged output: the file is swapped for a
    /// different one between the writer's finish and the read-back (the `afterFinish` seam).
    func testVerificationRefusesAWrongCopyAndWrongConformInstants() async throws {
        // remuxDataMismatch: same structure, different pictures.
        var base = TimedClipSpec.cfr(count: 30, num: 30, den: 1)
        base.codec = "apch"
        let source = url("v-src.mov")
        try await makeTimedClip(at: source, base)
        var other = base
        other.levelShift = 100
        let impostor = url("v-impostor.mov")
        try await makeTimedClip(at: impostor, other)
        let dest = url("never.mov")
        func swapIn(_ file: URL) -> PipelineHooks {
            var hooks = PipelineHooks()
            let part = partURL(for: dest)
            hooks.afterFinish = {
                try? FileManager.default.removeItem(at: part)
                try FileManager.default.copyItem(at: file, to: part)
            }
            return hooks
        }
        await assertThrows(.remuxDataMismatch("the first copied sample is not in the source")) {
            _ = try await Pipeline.run(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .none, copyVideo: true),
                                       destination: dest, overwrite: false, progress: nil, hooks: swapIn(impostor))
        }

        // conformMismatch: right count, one frame off the k/25 grid.
        var skewed = TimedClipSpec.cfr(count: 25, num: 25, den: 1)
        skewed.codec = "apch"
        skewed.pts[3] = exact(3 * 4 + 1, 100)
        let off = url("v-off.mov")
        try await makeTimedClip(at: off, skewed)
        await assertThrows(.conformMismatch("frame 3 is at 0.130 s, expected 0.120 s")) {
            _ = try await Pipeline.run(url: source, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .none, conformFPS: 25),
                                       destination: dest, overwrite: false, progress: nil, hooks: swapIn(off))
        }
    }

    /// Cancelling a conform (many outputs per source frame) or a copy leaves nothing behind and never hangs.
    func testCancelDuringConformAndRemuxLeavesNothing() async throws {
        var spec = TimedClipSpec.vfr(count: 300)
        spec.audio = TimedAudio(rate: 48_000, channels: 1, seconds: 14, aac: true)
        let source = url("cancel-src.mov")
        try await makeTimedClip(at: source, spec)
        let before = listing(dir)
        final class Box: @unchecked Sendable { var task: Task<ConvertResult, Error>? }
        for (label, recipe) in [("conform", Recipe(container: .mov, codec: .proRes422HQ, audio: .aac(bitrate: 128_000), conformFPS: 60)),
                                ("remux", Recipe(container: .mp4, codec: .h264, audio: .passthrough, copyVideo: true))] {
            let box = Box()
            let destination = url("cancel-\(label).mov")
            let task = Task {
                try await Pipeline.convert(url: source, recipe: recipe, destination: destination) { _ in box.task?.cancel() }
            }
            box.task = task
            if label == "remux" { task.cancel() } // an export of a tiny clip may finish before its first progress report
            do {
                _ = try await task.value
                XCTFail("\(label) must be cancelled")
            } catch PipelineError.cancelled {
            }
            XCTAssertEqual(listing(dir), before, label)
        }
    }

    // MARK: - Byte copies

    func testAudioPassthroughIsByteIdenticalInBothContainersAndUnderATrim() async throws {
        let source = try await makeGOPSource("bytes.mov")
        let sourcePackets = try await compressedPackets(source, type: .audio)
        for (label, container) in [("mov", OutputContainer.mov), ("mp4", OutputContainer.mp4)] {
            let out = url("bytes-\(label).\(label)")
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: container, codec: .h264, audio: .passthrough), destination: out)
            let packets = try await compressedPackets(out, type: .audio)
            XCTAssertEqual(packets, sourcePackets, "\(label): every compressed audio packet identical")
            e3Measure("audio byte copy \(label)", "packets=\(packets.count) identical=\(packets == sourcePackets)")

            // Trimmed: the output packets are a contiguous run of the source's.
            let trimmed = url("bytes-trim-\(label).\(label)")
            _ = try await Pipeline.convert(
                url: source,
                recipe: Recipe(container: container, codec: .h264, audio: .passthrough, trim: Trim(start: exact(16, 30), duration: exact(45, 30))),
                destination: trimmed)
            let run = try await compressedPackets(trimmed, type: .audio)
            let first = sourcePackets.firstIndex(of: run[0])
            XCTAssertNotNil(first)
            if let first { XCTAssertEqual(Array(sourcePackets[first..<(first + run.count)]), run, "\(label): trimmed audio = contiguous source packets") }
        }
    }

    // MARK: - Remux

    private func allVideoSamples(_ url: URL) async throws -> [Data] { try await compressedPackets(url, type: .video) }

    func testRemuxH264MovToMp4AndBackIsByteIdentical() async throws {
        let source = try await makeGOPSource("remux-src.mov")
        let sourceSamples = try await allVideoSamples(source)
        let sourceAudio = try await compressedPackets(source, type: .audio)
        let sourceFacts = try await readFacts(source)

        let mp4 = url("remux.mp4")
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mp4, codec: .h264, audio: .passthrough, copyVideo: true), destination: mp4)
        XCTAssertTrue(result.videoCopied)
        XCTAssertEqual(result.framesWritten, 90)
        keep(source); keep(mp4)
        let mp4Samples = try await allVideoSamples(mp4)
        XCTAssertEqual(mp4Samples, sourceSamples, "all 90 video samples byte-identical")
        let mp4Facts = try await readFacts(mp4)
        XCTAssertEqual(mp4Facts.video.codec, sourceFacts.video.codec)
        let sourcePTS = try await decodedFrames(source).map { $0.pts.seconds }
        let mp4PTS = try await decodedFrames(mp4).map { $0.pts.seconds }
        XCTAssertEqual(mp4PTS, sourcePTS, "presentation times preserved through the MP4 edit list")
        XCTAssertEqual(mp4Facts.tags, sourceFacts.tags)
        let mp4Audio = try await compressedPackets(mp4, type: .audio)
        XCTAssertEqual(mp4Audio, sourceAudio)

        let back = url("remux-back.mov")
        _ = try await Pipeline.convert(url: mp4, recipe: Recipe(container: .mov, codec: .h264, audio: .none, copyVideo: true), destination: back)
        let backSamples = try await allVideoSamples(back)
        XCTAssertEqual(backSamples, sourceSamples)
        let backFacts = try await readFacts(back)
        XCTAssertEqual(backFacts.audioTrackCount, 0)
        e3Measure("remux H.264 mov->mp4->mov", "packets=\(mp4Samples.count)/\(backSamples.count) of \(sourceSamples.count) identical=\(mp4Samples == sourceSamples && backSamples == sourceSamples) fourcc=\(mp4Facts.video.codec) audioPackets=\(mp4Audio.count)")
    }

    func testRemuxHEVCAndProResRewrap() async throws {
        var hevc = TimedClipSpec.cfr(count: 30, num: 30, den: 1)
        hevc.codec = "hvc1"
        hevc.width = 320
        hevc.height = 192
        let hevcSource = url("hevc.mov")
        try await makeTimedClip(at: hevcSource, hevc)
        let hevcOut = url("hevc.mp4")
        _ = try await Pipeline.convert(url: hevcSource, recipe: Recipe(container: .mp4, codec: .hevc, audio: .none, copyVideo: true), destination: hevcOut)
        let hevcIn = try await allVideoSamples(hevcSource)
        let hevcOutSamples = try await allVideoSamples(hevcOut)
        XCTAssertEqual(hevcOutSamples, hevcIn)
        let hevcCodec = try await readFacts(hevcOut).video.codec
        XCTAssertEqual(hevcCodec, "hvc1")

        var prores = TimedClipSpec.cfr(count: 12, num: 30, den: 1)
        prores.codec = "apch"
        let proSource = url("pro.mov")
        try await makeTimedClip(at: proSource, prores)
        let proOut = url("pro-copy.mov")
        _ = try await Pipeline.convert(url: proSource, recipe: Recipe(container: .mov, codec: .proRes422HQ, audio: .none, copyVideo: true), destination: proOut)
        let proIn = try await allVideoSamples(proSource)
        let proOutSamples = try await allVideoSamples(proOut)
        XCTAssertEqual(proOutSamples, proIn)
        let proCodec = try await readFacts(proOut).video.codec
        XCTAssertEqual(proCodec, "apch")
        e3Measure("remux HEVC mov->mp4 / ProRes mov->mov", "hevcPackets=\(hevcOutSamples.count) identical=\(hevcOutSamples == hevcIn); proResPackets=\(proOutSamples.count) identical=\(proOutSamples == proIn)")

        // ProRes cannot go into MP4: typed, nothing written.
        await assertThrows(.containerCodecUnsupported(codec: "apch", container: "mp4")) {
            _ = try await Pipeline.convert(url: proSource, recipe: Recipe(container: .mp4, codec: .h264, audio: .none, copyVideo: true),
                                           destination: url("never.mp4"))
        }
    }

    func testRemuxRefusesAnythingThatWouldReEncode() async throws {
        let source = try await makeGOPSource("remux-conflict.mov")
        let out = url("never.mp4")
        func copy(_ edit: (inout Recipe) -> Void) -> Recipe {
            var r = Recipe(container: .mp4, codec: .h264, copyVideo: true)
            edit(&r)
            return r
        }
        await assertThrows(.remuxOptionConflict("colour tags")) {
            _ = try await Pipeline.convert(url: source, recipe: copy { $0.colorTags = ColorTags(primaries: "ITU_R_709_2") }, destination: out)
        }
        await assertThrows(.remuxOptionConflict("colour tags")) {
            _ = try await Pipeline.convert(url: source, recipe: copy { $0.colorTags = ColorTags(matrix: "ITU_R_601_4") }, destination: out)
        }
        await assertThrows(.remuxOptionConflict("a crop")) {
            _ = try await Pipeline.convert(url: source, recipe: copy { $0.crop = Crop(left: 2, right: 0, top: 0, bottom: 0) }, destination: out)
        }
        await assertThrows(.remuxOptionConflict("an output size")) {
            _ = try await Pipeline.convert(url: source, recipe: copy { $0.size = OutputSize(width: 80, height: 48) }, destination: out)
        }
        await assertThrows(.remuxOptionConflict("a frame-rate conform")) {
            _ = try await Pipeline.convert(url: source, recipe: copy { $0.conformFPS = 25 }, destination: out)
        }
    }

    /// A trim that does not start on a sync sample: the export session cuts frame-exactly through an edit list
    /// (the GOP lead-in stays in the file, hidden). B-frame H.264, frames 16 … 60 of 90.
    func testRemuxTrimNotOnASyncSampleIsFrameExactOnBFrameH264() async throws {
        let source = try await makeGOPSource("remux-trim.mov")
        let frames = try await sourceFrames(source)
        XCTAssertFalse(frames[16].isSync, "frame 16 is mid-GOP")
        for (label, container) in [("mp4", OutputContainer.mp4), ("mov", OutputContainer.mov)] {
            let out = url("remux-trim-out.\(label)")
            let result = try await Pipeline.convert(
                url: source,
                recipe: Recipe(container: container, codec: .h264, audio: .passthrough,
                               trim: Trim(start: exact(16, 30), duration: exact(45, 30)), copyVideo: true),
                destination: out)
            XCTAssertTrue(result.videoCopied)
            XCTAssertEqual(result.framesWritten, 45)
            let probe = try await Pipeline.probe(out)
            XCTAssertEqual(probe.frameCount, 45)
            let decoded = try await decodedFrames(out)
            XCTAssertEqual(decoded.count, 45)
            XCTAssertEqual(CMTimeCompare(decoded.first!.pts, .zero), 0)
            XCTAssertEqual(CMTimeCompare(decoded.last!.pts, exact(44, 30)), 0)
            XCTAssertEqual(frameIndex(forLevel: decoded.first!.level, among: 90), 16)
            XCTAssertEqual(frameIndex(forLevel: decoded.last!.level, among: 90), 60)
            let audio = try await decodedAudio(out)
            XCTAssertLessThanOrEqual(abs(audio.frames - 72_000), 1)
            let packets = try await allVideoSamples(out)
            e3Measure("remux trim not on sync (\(label))", "presented=\(probe.frameCount ?? -1) packets=\(packets.count) duration=\(probe.duration) first/last frame=16/60 audioFrames=\(audio.frames)")
        }
    }

    /// Source with an edit list (AVFoundation-written MP4) and a source built from several edit segments.
    func testRemuxKeepsThePresentedFramesOfEditListSources() async throws {
        let mov = try await makeGOPSource("remux-mid.mov")
        let mp4 = url("remux-mid.mp4")
        _ = try await Pipeline.convert(url: mov, recipe: Recipe(container: .mp4, codec: .h264, audio: .passthrough, copyVideo: true), destination: mp4)
        let out = url("remux-mid-out.mov")
        let result = try await Pipeline.convert(
            url: mp4,
            recipe: Recipe(container: .mov, codec: .h264, audio: .passthrough, trim: Trim(start: exact(30, 30), duration: exact(30, 30)), copyVideo: true),
            destination: out)
        XCTAssertEqual(result.framesWritten, 30)
        let decoded = try await decodedFrames(out)
        XCTAssertEqual(decoded.count, 30)
        XCTAssertEqual(frameIndex(forLevel: decoded.first!.level, among: 90), 30)
        XCTAssertEqual(frameIndex(forLevel: decoded.last!.level, among: 90), 59)
        let audio = try await decodedAudio(out)
        XCTAssertLessThanOrEqual(abs(audio.frames - 48_000), 1, "1 s of audio")

        // Several edit segments (ProRes 30 fps, 30 frames): [1 s … 2 s) then [0 s … 1 s) swapped back to back is not
        // possible with one track order, so cut [0.5 … 1.0) and [0 … 0.5) into a 1 s movie.
        var spec = ClipSpec()
        spec.frames = 30
        spec.tags = tags709
        let multi = url("multi-edit.mov")
        try await makeEditListClip(at: multi, spec: spec, segments: [(sourceStart: 0.5, sourceEnd: 1.0, destinationStart: 0.5),
                                                                       (sourceStart: 0.0, sourceEnd: 0.5, destinationStart: 0.0)])
        let before = try await Pipeline.probe(multi)
        let copy = url("multi-edit-copy.mov")
        let r = try await Pipeline.convert(url: multi, recipe: Recipe(container: .mov, codec: .h264, audio: .none, copyVideo: true), destination: copy)
        let after = try await Pipeline.probe(copy)
        e3Measure("remux of a multi-segment edit list", "source presented=\(before.frameCount ?? -1) copy presented=\(after.frameCount ?? -1) result=\(r.framesWritten)")
        XCTAssertEqual(after.frameCount, before.frameCount)
        XCTAssertEqual(after.duration, before.duration, accuracy: 1.0 / 30)
    }

    func testRemuxWithoutAudioAndTheAACRefusal() async throws {
        let source = try await makeGOPSource("remux-audio.mov")
        let sourceSamples = try await allVideoSamples(source)
        let silent = url("remux-silent.mp4")
        let r = try await Pipeline.convert(url: source, recipe: Recipe(container: .mp4, codec: .h264, audio: .none, copyVideo: true), destination: silent)
        XCTAssertEqual(r.framesWritten, 90)
        XCTAssertFalse(r.audioPassedThrough)
        let facts = try await readFacts(silent)
        XCTAssertEqual(facts.audioTrackCount, 0)
        let silentSamples = try await allVideoSamples(silent)
        XCTAssertEqual(silentSamples, sourceSamples, "video untouched in the video-only composition")
        // With a trim too.
        let silentCut = url("remux-silent-cut.mov")
        let c = try await Pipeline.convert(
            url: source, recipe: Recipe(container: .mov, codec: .h264, audio: .none, trim: Trim(start: exact(16, 30), duration: exact(45, 30)), copyVideo: true),
            destination: silentCut)
        XCTAssertEqual(c.framesWritten, 45)
        let cutFacts = try await readFacts(silentCut)
        XCTAssertEqual(cutFacts.audioTrackCount, 0)
        // A remux never re-encodes: AAC is refused, nothing written.
        await assertThrows(.remuxAudioTranscodeUnsupported) {
            _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mp4, codec: .h264, audio: .aac(bitrate: 128_000), copyVideo: true),
                                           destination: url("never.mp4"))
        }
    }

    private func sourceFrames(_ url: URL) async throws -> [SourceFrame] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let segments = try await track.load(.segments)
        return try SourceFrames.load(track: track, segments: segments)
    }

    // MARK: - Sync witness (60 s synthesized VFR clip, 10 flash + beep events)

    private var witnessSource: URL { dir.appendingPathComponent("witness-60s.mov") }

    /// The source itself is in sync (the measurement is sound).
    func testSyncWitnessMeasurementOnTheSourceIsExact() async throws {
        let events = try await SyncWitness.synthesize(to: witnessSource, seconds: 60)
        let report = try SyncWitness.compare(events: events, measurement: try await SyncWitness.measure(url: witnessSource))
        e3Measure("sync witness source", "events=\(report.events) maxAV=\(report.maxAVError) maxFlash=\(report.maxFlashError) maxBeep=\(report.maxBeepError)")
        XCTAssertLessThan(report.maxAVError, 0.001)
    }

    /// A trim keeps video and audio on the same instants: the events inside [20 s, 50 s) land at t - 20 s.
    func testSyncWitnessSurvivesATrimWithPassthroughAndAAC() async throws {
        let events = try await SyncWitness.synthesize(to: witnessSource, seconds: 60)
        let kept = events.filter { $0 >= 20 && $0 < 50 }
        XCTAssertGreaterThanOrEqual(kept.count, 4)
        for (name, audio) in [("copy", AudioMode.passthrough), ("aac", AudioMode.aac(bitrate: 192_000))] {
            let out = url("witness-trim-\(name).mov")
            _ = try await Pipeline.convert(
                url: witnessSource,
                recipe: Recipe(container: .mov, codec: .h264, audio: audio, trim: Trim(start: exact(12000, 600), duration: exact(30, 1))),
                destination: out)
            let m = try await SyncWitness.measure(url: out)
            XCTAssertEqual(m.flashes.count, kept.count)
            XCTAssertEqual(m.beeps.count, kept.count)
            var flash = 0.0, beep = 0.0
            for (i, t) in kept.enumerated() {
                flash = max(flash, abs(m.flashes[i] - (t - 20)))
                beep = max(beep, abs(m.beeps[i] - (t - 20)))
            }
            e3Measure("sync witness trim [20,50) \(name)", "events=\(kept.count) maxFlashError=\(flash) maxBeepError=\(String(format: "%.6f", beep))")
            XCTAssertLessThan(flash, 1e-9, "video frames keep their spacing exactly")
            XCTAssertLessThanOrEqual(beep, 1.0 / 48_000, "audio is cut to within one sample")
        }
    }

    /// The gate: conform keeps A/V within half an output frame at every supported rate (nearest-frame rule).
    func testSyncWitnessIsWithinHalfAFrameAtEveryConformRate() async throws {
        let events = try await SyncWitness.synthesize(to: witnessSource, seconds: 60)
        for fps in [23.976, 25, 29.97, 30, 50, 59.94, 60] {
            for (name, audio) in [("copy", AudioMode.passthrough), ("aac", AudioMode.aac(bitrate: 192_000))] where name == "copy" || fps == 25 || fps == 30 {
                let out = url("witness-\(fps)-\(name).mov")
                _ = try await Pipeline.convert(url: witnessSource, recipe: Recipe(container: .mov, codec: .h264, audio: audio, conformFPS: fps),
                                               destination: out)
                let r = try SyncWitness.compare(events: events, measurement: try await SyncWitness.measure(url: out))
                let frame = 1 / (ConformRate(fps: fps)!.fps)
                e3Measure("sync witness \(fps)-\(name)", "events=\(r.events) maxAV=\(String(format: "%.5f", r.maxAVError)) s = \(String(format: "%.3f", r.maxAVError / frame)) output frames; maxFlash=\(String(format: "%.5f", r.maxFlashError)) maxBeep=\(String(format: "%.6f", r.maxBeepError))")
                XCTAssertLessThanOrEqual(r.maxFlashError, 0.5 * frame + 1e-9, "\(fps) fps \(name): video event time")
                XCTAssertLessThanOrEqual(r.maxBeepError, 1.0 / 48_000, "\(fps) fps \(name): audio moved by at most one sample")
                XCTAssertLessThanOrEqual(r.maxAVError, 0.5 * frame + 1.0 / 48_000, "\(fps) fps \(name)")
            }
        }
    }

    // MARK: - Untrimmed LPCM passthrough keeps every sample (track time ranges are only 1/600 s precise)

    /// 16-bit mono LPCM source of exactly `samples` samples (not a multiple of rate / 600) and a longer video.
    private func makePCMSource(_ name: String, rate: Int, samples: Int, container: AVFileType) async throws -> URL {
        var spec = TimedClipSpec.cfr(count: 130, num: 30, den: 1)
        spec.fileType = container
        // + 0.5 so Int(seconds * rate) in the fixture lands on `samples` whatever the rounding.
        spec.audio = TimedAudio(rate: rate, channels: 1, seconds: (Double(samples) + 0.5) / Double(rate))
        let u = url(name)
        try await makeTimedClip(at: u, spec)
        return u
    }

    private func storedFrames(_ file: URL) async throws -> Int {
        let asset = AVURLAsset(url: file)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        return try AudioPlanner.storedFrameCount(of: track, in: asset)
    }

    func testUntrimmedLPCMPassthroughKeepsEverySampleWhenTheCountIsNotAMultipleOfRateOver600() async throws {
        // 130048 @ 32 kHz is the real Candle Hall.mov; 144015 @ 48 kHz is another odd count (80 samples per 1/600 s).
        for (rate, samples) in [(32_000, 130_048), (48_000, 144_015)] {
            XCTAssertNotEqual(samples % (rate / 600), 0)
            for (label, container) in [("mov", OutputContainer.mov), ("mp4", OutputContainer.mp4)] {
                let source = try await makePCMSource("pcm-\(rate)-src-\(label).mov", rate: rate, samples: samples, container: .mov)
                let sourceFrames = try await storedFrames(source)
                XCTAssertEqual(sourceFrames, samples, "fixture")
                let out = url("pcm-\(rate)-\(label).\(label)")
                let result = try await Pipeline.convert(
                    url: source, recipe: Recipe(container: container, codec: .h264, audio: .passthrough), destination: out)
                XCTAssertTrue(result.audioPassedThrough, "\(rate) \(label)")
                let written = try await storedFrames(out)
                XCTAssertEqual(written, samples, "\(rate) Hz \(label): every source sample is in the output")
            }
        }
    }

    func testUntrimmedLPCMVerificationStillRefusesAMissingSample() async throws {
        for (label, container) in [("mov", OutputContainer.mov), ("mp4", OutputContainer.mp4)] {
            let source = try await makePCMSource("pcm-skew-src-\(label).mov", rate: 32_000, samples: 130_048, container: .mov)
            var hooks = PipelineHooks()
            hooks.audioFrameSkew = -1
            let recipe = Recipe(container: container, codec: .h264, audio: .passthrough)
            do {
                _ = try await Pipeline.run(url: source, recipe: recipe, destination: url("pcm-skew.\(label)"),
                                           overwrite: false, progress: nil, hooks: hooks)
                XCTFail("a single missing sample must be refused (\(label))")
            } catch PipelineError.audioMismatch(let message) {
                XCTAssertTrue(message.contains("LPCM") && message.contains("samples"), message)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url("pcm-skew.\(label)").path), "no output published")
        }
    }
}

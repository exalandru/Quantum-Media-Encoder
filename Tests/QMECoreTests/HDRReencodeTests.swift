import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
@testable import QMECore

/// A3 / A4 witnesses: an HDR source re-encoded without geometry (decoded frames straight to the encoder) keeps its
/// code values, its tags and its mastering metadata, and never gets a Dolby Vision record.
final class HDRReencodeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("qme-hdr-reencode-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private let x420 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange

    private func bars(_ f: HDRFrameCodes) -> [Int] {
        (0..<8).map { f.luma($0 * f.width / 8 + f.width / 16, f.height / 4) }
    }

    /// Worst distance of the eight bar centres and of the ramp (bottom rows) from the written codes, plus chroma.
    /// Bars and chroma use `tolerance`; the ramp (a lossy encoder at the 1 Mb/s floor of the auto bitrate, one extra
    /// generation after the ProRes source) uses `rampTolerance` and its measured worst is printed.
    private func assertBars(_ f: HDRFrameCodes, tolerance: Int, rampTolerance: Int = 6, _ label: String,
                            file: StaticString = #filePath, line: UInt = #line) -> String {
        var worst = 0, rampWorst = 0, chromaWorst = 0
        for (i, got) in bars(f).enumerated() {
            let d = abs(got - hdrGreyBarCodes[i]); worst = max(worst, d)
            XCTAssertLessThanOrEqual(d, tolerance, "\(label) bar \(i): \(got) vs \(hdrGreyBarCodes[i])", file: file, line: line)
        }
        let row = f.height - 5
        for x in stride(from: 8, to: f.width - 8, by: 16) {
            let want = 64 + (940 - 64) * x / (f.width - 1)
            let d = abs(f.luma(x, row) - want); rampWorst = max(rampWorst, d)
            XCTAssertLessThanOrEqual(d, rampTolerance, "\(label) ramp x=\(x): \(f.luma(x, row)) vs \(want)", file: file, line: line)
        }
        for x in stride(from: 8, to: f.width - 8, by: 40) {
            let c = f.chroma(x, f.height / 4)
            chromaWorst = max(chromaWorst, abs(c.cb - 512), abs(c.cr - 512))
            XCTAssertLessThanOrEqual(abs(c.cb - 512), tolerance, "\(label) Cb", file: file, line: line)
            XCTAssertLessThanOrEqual(abs(c.cr - 512), tolerance, "\(label) Cr", file: file, line: line)
        }
        return "bars \(worst) (limit \(tolerance)), chroma \(chromaWorst) (limit \(tolerance)), ramp \(rampWorst) (limit \(rampTolerance))"
    }

    private func reencode(_ spec: HDRClipSpec, codec: OutputCodec, bitDepth: Int?, container: OutputContainer,
                          name: String) async throws -> (out: URL, events: [String]) {
        let source = dir.appendingPathComponent("\(name)-src.mov")
        try await makeHDRClip(at: source, spec)
        let out = dir.appendingPathComponent("\(name).\(container.rawValue)")
        let collector = HDREventCollector()
        let result = try await Pipeline.convert(
            url: source, recipe: Recipe(container: container, codec: codec, bitDepth: bitDepth),
            destination: out, events: collector.sink)
        XCTAssertFalse(result.videoCopied)
        XCTAssertEqual(result.framesWritten, spec.frames)
        return (out, collector.messages)
    }

    private func assertHDRFile(_ out: URL, transfer: HDRTransfer, spec: HDRClipSpec, depth: Int?, chroma: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let fd = try await videoFormatDescription(out)
        let tags = VideoColorFacts(fd)
        XCTAssertEqual(tags.primaries, "ITU_R_2020", file: file, line: line)
        XCTAssertEqual(tags.transfer, transfer == .pq ? "SMPTE_ST_2084_PQ" : "ITU_R_2100_HLG", file: file, line: line)
        XCTAssertEqual(tags.matrix, "ITU_R_2020", file: file, line: line)
        XCTAssertEqual(tags.range, "video", file: file, line: line)
        let facts = EncodedVideoFacts(fd)
        XCTAssertEqual(facts.bitDepth, depth, file: file, line: line)
        XCTAssertEqual(facts.chroma, chroma, file: file, line: line)
        let meta = HDRMetadataFacts(fd)
        XCTAssertEqual(meta.masteringDisplay, spec.mastering, "mastering display bytes", file: file, line: line)
        XCTAssertEqual(meta.contentLight, spec.contentLight, "content light level bytes", file: file, line: line)
        XCTAssertNil(meta.dolbyVisionRecord, "no Dolby Vision record", file: file, line: line)
    }

    // MARK: A3: HEVC Main10

    func testPQBarsThroughHEVCMain10KeepCodesTagsAndMetadata() async throws {
        let spec = HDRClipSpec(carrier: .proRes422HQ, transfer: .pq, mastering: hdrMasteringBytes, contentLight: hdrContentLightBytes)
        for container in [OutputContainer.mov, .mp4] {
            let r = try await reencode(spec, codec: .hevc, bitDepth: 10, container: container, name: "pq-\(container.rawValue)")
            try await assertHDRFile(r.out, transfer: .pq, spec: spec, depth: 10, chroma: "420")
            let frame = try await readHDRFrame(r.out, format: x420)
            let worst = assertBars(frame, tolerance: 2, "PQ HEVC10 \(container)")
            print("A3 witness PQ HEVC Main10 \(container): \(worst)")
        }
    }

    func testHLGBarsThroughHEVCMain10HaveNoDolbyVisionRecord() async throws {
        let spec = HDRClipSpec(carrier: .proRes422HQ, transfer: .hlg)
        let r = try await reencode(spec, codec: .hevc, bitDepth: 10, container: .mov, name: "hlg")
        try await assertHDRFile(r.out, transfer: .hlg, spec: spec, depth: 10, chroma: "420")
        let worst = assertBars(try await readHDRFrame(r.out, format: x420), tolerance: 2, "HLG HEVC10")
        print("A3 witness HLG HEVC Main10: \(worst)")
        XCTAssertTrue(r.events.contains { $0.contains("none is written") }, "a source without mastering metadata: the log says none is written")
    }

    func testHEVCSourceWithAWriterInsertedDolbyVisionRecordLosesItAndSaysSo() async throws {
        let spec = HDRClipSpec(carrier: .hevcMain10, transfer: .hlg, mastering: hdrMasteringBytes,
                               contentLight: hdrContentLightBytes, writerInsertsDolbyVision: true)
        let source = dir.appendingPathComponent("dv-src.mov")
        try await makeHDRClip(at: source, spec)
        let sourceFD = try await videoFormatDescription(source)
        XCTAssertNotNil(HDRMetadataFacts(sourceFD).dolbyVision, "the source has the record")
        let out = dir.appendingPathComponent("dv-out.mov")
        let collector = HDREventCollector()
        _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .hevc, bitDepth: 10),
                                       destination: out, events: collector.sink)
        try await assertHDRFile(out, transfer: .hlg, spec: spec, depth: 10, chroma: "420")
        XCTAssertTrue(collector.messages.contains { $0.hasPrefix("Dolby Vision metadata (profile 8.4) is not kept") }, "\(collector.messages)")
    }

    func testSDRSourceIntoHEVC10KeepsItsTagsAndWritesNoHDRMetadata() async throws {
        let source = dir.appendingPathComponent("sdr-src.mov")
        try await makeClip(at: source, ClipSpec(codec: "apch", tags: tags709))
        let out = dir.appendingPathComponent("sdr-10.mov")
        _ = try await Pipeline.convert(url: source, recipe: Recipe(container: .mov, codec: .hevc, bitDepth: 10), destination: out)
        let fd = try await videoFormatDescription(out)
        XCTAssertEqual(EncodedVideoFacts(fd).bitDepth, 10)
        XCTAssertEqual(VideoColorFacts(fd).transfer, "ITU_R_709_2")
        XCTAssertNil(VideoColorFacts(fd).hdrTransfer)
        XCTAssertNil(HDRMetadataFacts(fd).masteringDisplay)
    }

    func testPixelFormatCapabilityIsMeasuredPerBitDepth() async throws {
        PixelFormatCapability.resetCache()
        let eight = try await PixelFormatCapability.measure(codec: .hevc)
        let ten = try await PixelFormatCapability.measure(codec: .hevc, bitDepth: 10)
        XCTAssertEqual(eight.label, "420v"); XCTAssertEqual(eight.bitDepth, 8)
        XCTAssertEqual(ten.label, "x420"); XCTAssertEqual(ten.bitDepth, 10)
        let attempts = PixelFormatCapability.encodeAttempts
        _ = try await PixelFormatCapability.measure(codec: .hevc, bitDepth: 10)
        _ = try await PixelFormatCapability.measure(codec: .hevc)
        XCTAssertEqual(PixelFormatCapability.encodeAttempts, attempts, "both depths are served from the cache")
    }

    func testBitDepthIsRefusedForCodecsThatHaveNone() async throws {
        let source = dir.appendingPathComponent("src.mov")
        try await makeClip(at: source, ClipSpec(codec: "apch", tags: tags709))
        for (codec, depth) in [(OutputCodec.h264, 10), (.proRes422HQ, 10), (.hevc, 12)] {
            let before = listing(dir)
            do {
                _ = try await Pipeline.convert(url: source, recipe: Recipe(container: codec.isProRes ? .mov : .mp4, codec: codec, bitDepth: depth),
                                               destination: dir.appendingPathComponent("never.\(codec.isProRes ? "mov" : "mp4")"))
                XCTFail("\(codec) at \(depth) bits must be refused")
            } catch let e as PipelineError {
                XCTAssertEqual(e, .bitDepthUnsupported(codec: codec.displayName, bitDepth: depth))
            }
            XCTAssertEqual(listing(dir), before, "nothing written")
        }
    }

    // MARK: A4: ProRes

    func testHDRBarsThroughProResKeepCodesTagsAndMetadataWithinOneCode() async throws {
        let cases: [(OutputCodec, OSType, String)] = [
            (.proRes422HQ, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, "422"),
            (.proRes4444, kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, "444"),
            (.proRes4444XQ, kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, "444"),
        ]
        for transfer in [HDRTransfer.pq, .hlg] {
            let spec = HDRClipSpec(carrier: .proRes4444, transfer: transfer, mastering: hdrMasteringBytes, contentLight: hdrContentLightBytes)
            for (codec, format, chroma) in cases {
                let name = "\(transfer.rawValue)-\(codec.rawValue)"
                let r = try await reencode(spec, codec: codec, bitDepth: nil, container: .mov, name: name)
                try await assertHDRFile(r.out, transfer: transfer, spec: spec, depth: nil, chroma: chroma)
                let worst = assertBars(try await readHDRFrame(r.out, format: format), tolerance: 1, rampTolerance: 1, name)
                print("A4 witness \(name): \(worst)")
            }
        }
    }

    // MARK: A6: geometry through the linear-light chain

    private func resizedRecipe(_ codec: OutputCodec, bitDepth: Int?, container: OutputContainer = .mov) -> Recipe {
        Recipe(container: container, codec: codec, size: OutputSize(width: 160, height: 90), fit: .stretch, bitDepth: bitDepth)
    }

    func testResizedHDRBarsKeepCodesTagsAndMetadataInHEVC10AndProRes() async throws {
        for transfer in [HDRTransfer.pq, .hlg] {
            let spec = HDRClipSpec(carrier: .proRes422HQ, transfer: transfer, mastering: hdrMasteringBytes, contentLight: hdrContentLightBytes)
            let source = dir.appendingPathComponent("rs-\(transfer.rawValue)-src.mov")
            try await makeHDRClip(at: source, spec)
            for (codec, depth, format, chroma, outDepth) in [(OutputCodec.hevc, 10 as Int?, x420, "420", 10 as Int?),
                                                            (.proRes422HQ, nil, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, "422", nil)] {
                let out = dir.appendingPathComponent("rs-\(transfer.rawValue)-\(codec.rawValue).mov")
                let result = try await Pipeline.convert(url: source, recipe: resizedRecipe(codec, bitDepth: depth), destination: out)
                XCTAssertEqual(result.framesWritten, spec.frames)
                try await assertHDRFile(out, transfer: transfer, spec: spec, depth: outDepth, chroma: chroma)
                let fd = try await videoFormatDescription(out)
                XCTAssertEqual(fd.videoDimensions.width, 160); XCTAssertEqual(fd.videoDimensions.height, 90)
                // 8 bars of 20 px: centres at x = 10 + 20 i, row 22 (the bar region is the top three quarters).
                let f = try await readHDRFrame(out, format: format)
                var worst = 0
                for i in 0..<8 {
                    worst = max(worst, abs(f.luma(10 + 20 * i, 22) - hdrGreyBarCodes[i]))
                    let c = f.chroma(10 + 20 * i, 22)
                    worst = max(worst, abs(c.cb - 512), abs(c.cr - 512))
                }
                print("A6 end-to-end \(transfer.rawValue) \(codec.rawValue) 320x180 -> 160x90: worst bar/chroma code difference \(worst) (limit 2)")
                XCTAssertLessThanOrEqual(worst, 2, "\(transfer) \(codec)")
            }
        }
    }

    func testResizedSaturatedBT2020ColourBarsKeepTheirCodesThroughProRes4444() async throws {
        let spec = HDRClipSpec(carrier: .proRes4444, transfer: .pq, pattern: .colourBars)
        let source = dir.appendingPathComponent("colour-src.mov")
        try await makeHDRClip(at: source, spec)
        let out = dir.appendingPathComponent("colour-out.mov")
        _ = try await Pipeline.convert(url: source, recipe: resizedRecipe(.proRes4444, bitDepth: nil), destination: out)
        let f = try await readHDRFrame(out, format: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        var worst = 0
        for (i, c) in hdrColourBarsRGB.enumerated() {
            let want = codes2020(r: c.r, g: c.g, b: c.b)
            let got = (y: f.luma(10 + 20 * i, 45), c: f.chroma(10 + 20 * i, 45))
            worst = max(worst, abs(got.y - want.y), abs(got.c.cb - want.cb), abs(got.c.cr - want.cr))
        }
        print("A6 end-to-end saturated BT.2020 colour bars PQ, 320x180 -> 160x90 ProRes 4444: worst code difference \(worst) (limit 2)")
        XCTAssertLessThanOrEqual(worst, 2)
    }
}

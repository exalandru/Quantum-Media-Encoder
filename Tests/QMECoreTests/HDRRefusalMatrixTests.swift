import XCTest
import AVFoundation
@testable import QMECore

/// A7: the refusal matrix of HDR scope A. One test per refused case, each with its exact message; every end-to-end
/// refusal leaves the directory exactly as it was (no output, no `.part`) and logs a failure event at the plan stage.
/// (Replaces `testHDRSourcesRefusedAndNothingWritten`, which refused every HDR source.)
final class HDRRefusalMatrixTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("qme-hdr-refusals-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func hdrSource(_ transfer: HDRTransfer, carrier: HDRCarrier = .proRes422HQ) async throws -> URL {
        let url = dir.appendingPathComponent("\(transfer.rawValue)-\(carrier).mov")
        if !FileManager.default.fileExists(atPath: url.path) { try await makeHDRClip(at: url, HDRClipSpec(carrier: carrier, transfer: transfer)) }
        return url
    }

    /// Runs the conversion, expects exactly `error` with exactly `message`, an unchanged directory and a plan-stage
    /// failure event carrying the message.
    private func assertRefused(_ source: URL, _ recipe: Recipe, _ error: PipelineError, _ message: String,
                               stage: PipelineEvent.Stage = .plan, file: StaticString = #filePath, line: UInt = #line) async {
        let before = listing(dir)
        let collector = HDREventCollector()
        do {
            _ = try await Pipeline.convert(url: source, recipe: recipe,
                                           destination: dir.appendingPathComponent("never.\(recipe.container.rawValue)"),
                                           events: collector.sink)
            XCTFail("must be refused: \(message)", file: file, line: line)
        } catch let e as PipelineError {
            XCTAssertEqual(e, error, file: file, line: line)
            XCTAssertEqual(e.errorDescription, message, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
        XCTAssertEqual(listing(dir), before, "no output and no .part", file: file, line: line)
        let failure = collector.events.first { $0.message.hasPrefix("Failed:") }
        XCTAssertEqual(failure?.stage, stage, file: file, line: line)
        XCTAssertEqual(failure?.message, "Failed: " + message, file: file, line: line)
    }

    // MARK: 8-bit outputs

    func testHDRIntoH264IsRefused() async throws {
        await assertRefused(try await hdrSource(.pq), Recipe(container: .mp4, codec: .h264),
                            .hdrNeedsTenBitOutput(transfer: "PQ", codec: "H.264"),
                            "This file is HDR (PQ). H.264 here is 8-bit and cannot hold it. Choose HEVC 10-bit or ProRes, or convert to SDR (not available in this version). Nothing will be written.")
    }

    func testHLGIntoHEVCWithoutABitDepthIsRefusedAsEightBit() async throws {
        await assertRefused(try await hdrSource(.hlg), Recipe(container: .mp4, codec: .hevc),
                            .hdrNeedsTenBitOutput(transfer: "HLG", codec: "HEVC 8-bit"),
                            "This file is HDR (HLG). HEVC 8-bit here is 8-bit and cannot hold it. Choose HEVC 10-bit or ProRes, or convert to SDR (not available in this version). Nothing will be written.")
    }

    func testHDRIntoHEVCAtEightBitsIsRefused() async throws {
        await assertRefused(try await hdrSource(.pq), Recipe(container: .mov, codec: .hevc, bitDepth: 8),
                            .hdrNeedsTenBitOutput(transfer: "PQ", codec: "HEVC 8-bit"),
                            "This file is HDR (PQ). HEVC 8-bit here is 8-bit and cannot hold it. Choose HEVC 10-bit or ProRes, or convert to SDR (not available in this version). Nothing will be written.")
    }

    // MARK: colour changes

    func testPQToHLGConversionIsRefused() async throws {
        await assertRefused(try await hdrSource(.pq),
                            Recipe(container: .mov, codec: .proRes422HQ, colorTags: ColorTags(transfer: "ITU_R_2100_HLG")),
                            .colorConversionUnsupported(field: "transfer"),
                            "The source declares its color transfer and the recipe asks for a different one. Converting transfer is not supported (only the matrix is converted); a bare retag would ship wrong colours.")
    }

    func testBT2020ToBT709PrimariesAreRefused() async throws {
        await assertRefused(try await hdrSource(.hlg),
                            Recipe(container: .mov, codec: .hevc, colorTags: ColorTags(primaries: "ITU_R_709_2"), bitDepth: 10),
                            .colorConversionUnsupported(field: "primaries"),
                            "The source declares its color primaries and the recipe asks for a different one. Converting primaries is not supported (only the matrix is converted); a bare retag would ship wrong colours.")
    }

    func testHDRToSDRTransferIsRefused() async throws {
        await assertRefused(try await hdrSource(.pq),
                            Recipe(container: .mov, codec: .hevc, colorTags: ColorTags(transfer: "ITU_R_709_2"), bitDepth: 10),
                            .hdrToSDRUnsupported,
                            "HDR to SDR conversion (tone mapping) is not supported in this version. Nothing will be written.")
    }

    func testHDRWithAnotherMatrixIsRefused() async throws {
        await assertRefused(try await hdrSource(.pq),
                            Recipe(container: .mov, codec: .proRes422HQ, colorTags: ColorTags(matrix: "ITU_R_709_2")),
                            .hdrMatrixChangeUnsupported,
                            "This file is HDR: its colour matrix cannot be changed, because the colours would come out wrong. Keep the source matrix. Nothing will be written.")
    }

    func testHDRIntoAFullRangeRecipeIsRefused() async throws {
        await assertRefused(try await hdrSource(.pq),
                            Recipe(container: .mov, codec: .proRes422HQ, colorTags: ColorTags(range: "full")),
                            .colorRangeConflict(requested: "full", produced: "video"),
                            "Requested full range, but the encoder format produces video range")
    }

    func testCopyWithColourTagsStaysRefusedForHDRToo() async throws {
        await assertRefused(try await hdrSource(.pq),
                            Recipe(container: .mov, codec: .hevc, colorTags: ColorTags(transfer: "ITU_R_2100_HLG"), copyVideo: true),
                            .remuxOptionConflict("colour tags"),
                            "Video copy cannot be combined with colour tags: that would require re-encoding")
    }

    // MARK: sources

    func testSDRTaggedBT2020SourceIsRefusedWithItsOwnMessage() async throws {
        let url = dir.appendingPathComponent("wide.mov")
        try await makeClip(at: url, ClipSpec(codec: "apch", tags: (primaries: AVVideoColorPrimaries_ITU_R_2020,
                                                                    transfer: AVVideoTransferFunction_ITU_R_709_2,
                                                                    matrix: AVVideoYCbCrMatrix_ITU_R_2020)))
        let text = "SDR source tagged BT.2020 (wide gamut without an HDR transfer) — not supported in this version"
        await assertRefused(url, Recipe(container: .mov, codec: .proRes422HQ), .unsupportedSource(text),
                            "Unsupported source: " + text, stage: .probe)
        await assertRefused(url, Recipe(container: .mov, codec: .hevc, copyVideo: true), .unsupportedSource(text),
                            "Unsupported source: " + text, stage: .probe)
    }

    // MARK: bit depth

    func testABitDepthOnACodecThatHasNoneIsRefused() async throws {
        let source = try await hdrSource(.pq)
        await assertRefused(source, Recipe(container: .mp4, codec: .h264, bitDepth: 10), .bitDepthUnsupported(codec: "H.264", bitDepth: 10),
                            "H.264 cannot be written at 10 bits: only HEVC has a bit depth, 8 or 10.")
        await assertRefused(source, Recipe(container: .mov, codec: .proRes4444, bitDepth: 10), .bitDepthUnsupported(codec: "ProRes 4444", bitDepth: 10),
                            "ProRes 4444 cannot be written at 10 bits: only HEVC has a bit depth, 8 or 10.")
        await assertRefused(source, Recipe(container: .mov, codec: .hevc, bitDepth: 12), .bitDepthUnsupported(codec: "HEVC", bitDepth: 12),
                            "HEVC cannot be written at 12 bits: only HEVC has a bit depth, 8 or 10.")
    }

    // MARK: sources that cannot be generated: the pure decision with a hand-made report

    private func report(transfer: HDRTransfer? = .hlg, primaries: String? = "ITU_R_2020", matrix: String? = "ITU_R_2020",
                        range: String = "video", dolbyVision: DolbyVisionConfig? = nil) -> ProbeReport {
        ProbeReport(url: "/x.mov", container: "mov", supported: true, duration: 1, videoStart: 0, videoCodec: "hvc1",
                    videoCodecName: "HEVC", width: 64, height: 36, fps: 24, isVFR: false, frameCount: 24,
                    primaries: primaries, transfer: transfer?.tag, matrix: matrix, range: range, audioFormat: nil,
                    audioChannels: nil, audioSampleRate: nil, audioBitrate: nil, warnings: [],
                    hdrTransfer: transfer, wideGamutSDR: false, dolbyVision: dolbyVision)
    }

    private func dv(profile: Int, compatibility: Int) -> DolbyVisionConfig {
        DolbyVisionConfig(box: "dvcC", profile: profile, level: 6, rpuPresent: true, elPresent: false, blPresent: true,
                          blCompatibilityID: compatibility)
    }

    private let hevc10 = Recipe(container: .mov, codec: .hevc, bitDepth: 10)

    func testDolbyVisionProfilesWithoutAnHDRBaseLayerAreRefused() {
        for (profile, compatibility) in [(5, 0), (7, 6)] {
            let refusal = HDRPolicy.refusal(report: report(dolbyVision: dv(profile: profile, compatibility: compatibility)), recipe: hevc10)
            XCTAssertEqual(refusal, .dolbyVisionBaseLayerUnsupported(profile: profile))
            XCTAssertEqual(refusal?.errorDescription,
                           "Dolby Vision profile \(profile) has no HDR10/HLG base layer; converting it would give wrong colours. Nothing will be written.")
        }
    }

    func testDolbyVisionWithAnHLGOrHDR10BaseLayerIsConvertedAsThatBaseLayer() {
        XCTAssertNil(HDRPolicy.refusal(report: report(transfer: .hlg, dolbyVision: dv(profile: 8, compatibility: 4)), recipe: hevc10), "profile 8.4")
        XCTAssertNil(HDRPolicy.refusal(report: report(transfer: .pq, dolbyVision: dv(profile: 8, compatibility: 1)), recipe: hevc10), "profile 8.1")
    }

    func testDolbyVisionIsKeptOnACopyWhateverItsProfile() {
        var copy = hevc10
        copy.copyVideo = true
        XCTAssertNil(HDRPolicy.refusal(report: report(dolbyVision: dv(profile: 5, compatibility: 0)), recipe: copy))
    }

    func testHDRSourceMissingAColourTagIsRefusedNotAssumedAsBT709() {
        XCTAssertEqual(HDRPolicy.refusal(report: report(primaries: nil), recipe: hevc10), .colorTagsIncomplete(missing: ["primaries"]))
        XCTAssertEqual(HDRPolicy.refusal(report: report(primaries: nil, matrix: nil), recipe: hevc10),
                       .colorTagsIncomplete(missing: ["primaries", "matrix"]))
        // Declaring them in the recipe is allowed (a declaration, not a guess).
        var declared = hevc10
        declared.colorTags = ColorTags(primaries: "ITU_R_2020", matrix: "ITU_R_2020")
        XCTAssertNil(HDRPolicy.refusal(report: report(primaries: nil, matrix: nil), recipe: declared))
    }

    func testFullRangeHDRSourceIsRefused() {
        XCTAssertEqual(HDRPolicy.refusal(report: report(range: "full"), recipe: hevc10),
                       .colorRangeConflict(requested: "full", produced: "video"))
    }

    func testSDRSourcesAreNeverRefusedByThePolicy() {
        XCTAssertNil(HDRPolicy.refusal(report: report(transfer: nil, primaries: "ITU_R_709_2", matrix: "ITU_R_709_2"),
                                       recipe: Recipe(container: .mp4, codec: .h264)))
    }

    func testAcceptedHDRRecipes() {
        for recipe in [hevc10, Recipe(container: .mov, codec: .proRes422HQ), Recipe(container: .mov, codec: .proRes4444),
                       Recipe(container: .mov, codec: .proRes4444XQ), Recipe(container: .mov, codec: .hevc, copyVideo: true),
                       Recipe(container: .mov, codec: .hevc, size: OutputSize(width: 32, height: 18), bitDepth: 10)] {
            XCTAssertNil(HDRPolicy.refusal(report: report(), recipe: recipe), "\(recipe.codec)")
        }
    }
}

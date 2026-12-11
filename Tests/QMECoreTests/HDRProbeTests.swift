import XCTest
import AVFoundation
import CoreMedia
@testable import QMECore

/// A1 witness: the probe reports exactly what generated HDR clips were written with (the bytes the fixture wrote,
/// not bytes read from the engine), and tells HDR from wide-gamut SDR.
final class HDRProbeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("qme-hdr-probe-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func probe(_ spec: HDRClipSpec, _ name: String = "clip.mov") async throws -> ProbeReport {
        let url = dir.appendingPathComponent(name)
        try await makeHDRClip(at: url, spec)
        return try await Probe.probe(url)
    }

    func testPQHEVCWithMetadataIsReportedExactly() async throws {
        let r = try await probe(HDRClipSpec(carrier: .hevcMain10, transfer: .pq,
                                            mastering: hdrMasteringBytes, contentLight: hdrContentLightBytes))
        XCTAssertEqual(r.hdrTransfer, .pq)
        XCTAssertEqual(r.wideGamutSDR, false)
        XCTAssertEqual(r.bitDepth, 10)
        XCTAssertEqual(r.chromaFormat, "420")
        XCTAssertEqual(r.masteringDisplayColorVolume, hdrMasteringBytes)
        XCTAssertEqual(r.contentLightLevel, hdrContentLightBytes)
        XCTAssertNil(r.dolbyVision, "PQ gets no Dolby Vision record from the writer (measured)")
        XCTAssertEqual(r.primaries, "ITU_R_2020")
        XCTAssertEqual(r.transfer, "SMPTE_ST_2084_PQ")
        XCTAssertEqual(r.matrix, "ITU_R_2020")
        XCTAssertEqual(r.range, "video")
    }

    func testHLGHEVCWithoutMetadataReportsNoneAndNoDolbyVision() async throws {
        let r = try await probe(HDRClipSpec(carrier: .hevcMain10, transfer: .hlg))
        XCTAssertEqual(r.hdrTransfer, .hlg)
        XCTAssertEqual(r.bitDepth, 10)
        XCTAssertNil(r.masteringDisplayColorVolume)
        XCTAssertNil(r.contentLightLevel)
        XCTAssertNil(r.dolbyVision)
    }

    func testHLGHEVCWithTheWritersDolbyVisionRecordReportsItsFields() async throws {
        let r = try await probe(HDRClipSpec(carrier: .hevcMain10, transfer: .hlg, writerInsertsDolbyVision: true))
        // The record the writer adds for HLG (measured on macOS 27.2): dvvC, profile 8, level 1, RPU + base layer, no
        // enhancement layer, base-layer compatibility id 4 (HLG) = Dolby Vision 8.4.
        XCTAssertEqual(r.dolbyVision, DolbyVisionConfig(box: "dvvC", profile: 8, level: 1, rpuPresent: true,
                                                         elPresent: false, blPresent: true, blCompatibilityID: 4))
        XCTAssertEqual(r.hdrTransfer, .hlg)
    }

    func testDolbyVisionRecordParsingFromKnownBytes() {
        // 01 00 | 100d = 0001000 000001 1 0 1 | 40 = compatibility id 4
        let c = DolbyVisionConfig.parse(box: "dvcC", data: Data([0x01, 0x00, 0x10, 0x0d, 0x40, 0, 0, 0]))
        XCTAssertEqual(c, DolbyVisionConfig(box: "dvcC", profile: 8, level: 1, rpuPresent: true, elPresent: false,
                                            blPresent: true, blCompatibilityID: 4))
        // profile 5: 0001010 xxxxxx 1 0 1, compatibility id 0
        let p5 = DolbyVisionConfig.parse(box: "dvcC", data: Data([0x01, 0x00, 0x0a, 0x0d, 0x00]))
        XCTAssertEqual(p5?.profile, 5)
        XCTAssertEqual(p5?.blCompatibilityID, 0)
        XCTAssertNil(DolbyVisionConfig.parse(box: "dvcC", data: Data([1, 0, 0])), "too short to be a record")
    }

    func testProRes422AndProRes4444CarryMetadataToo() async throws {
        for carrier in [HDRCarrier.proRes422HQ, .proRes4444] {
            let r = try await probe(HDRClipSpec(carrier: carrier, transfer: .hlg, mastering: hdrMasteringBytes,
                                                contentLight: hdrContentLightBytes), "\(carrier).mov")
            XCTAssertEqual(r.hdrTransfer, .hlg, "\(carrier)")
            XCTAssertEqual(r.masteringDisplayColorVolume, hdrMasteringBytes, "\(carrier)")
            XCTAssertEqual(r.contentLightLevel, hdrContentLightBytes, "\(carrier)")
            XCTAssertNil(r.dolbyVision, "\(carrier)")
            XCTAssertEqual(r.chromaFormat, carrier == .proRes422HQ ? "422" : "444", "\(carrier)")
            XCTAssertNil(r.bitDepth, "ProRes states no bit depth in its description")
        }
    }

    func testSDRSourceHasNoHDRFacts() async throws {
        let url = dir.appendingPathComponent("sdr.mov")
        try await makeClip(at: url, ClipSpec(codec: "hvc1", tags: tags709))
        let r = try await Probe.probe(url)
        XCTAssertNil(r.hdrTransfer)
        XCTAssertEqual(r.wideGamutSDR, false)
        XCTAssertNil(r.masteringDisplayColorVolume)
        XCTAssertNil(r.contentLightLevel)
        XCTAssertNil(r.dolbyVision)
        XCTAssertEqual(r.bitDepth, 8)
        XCTAssertTrue(r.supported)
    }

    func testBT2020WithoutHDRTransferIsWideGamutSDRNotHDR() async throws {
        let url = dir.appendingPathComponent("wide.mov")
        try await makeClip(at: url, ClipSpec(codec: "hvc1", tags: (primaries: AVVideoColorPrimaries_ITU_R_2020,
                                                                    transfer: AVVideoTransferFunction_ITU_R_709_2,
                                                                    matrix: AVVideoYCbCrMatrix_ITU_R_2020)))
        let r = try await Probe.probe(url)
        XCTAssertNil(r.hdrTransfer)
        XCTAssertEqual(r.wideGamutSDR, true)
        XCTAssertFalse(r.supported)
        XCTAssertEqual(r.warnings, ["SDR source tagged BT.2020 (wide gamut without an HDR transfer) — not supported in this version"])
    }

    func testPQAndHLGSourcesAreReadableByTheProbe() async throws {
        for t in [HDRTransfer.pq, .hlg] {
            let r = try await probe(HDRClipSpec(transfer: t), "\(t).mov")
            XCTAssertTrue(r.supported, "\(t): whether a recipe may convert it is HDRPolicy's decision, not the probe's")
            XCTAssertEqual(r.wideGamutSDR, false)
            XCTAssertTrue(r.warnings.isEmpty, "\(t)")
        }
    }
}

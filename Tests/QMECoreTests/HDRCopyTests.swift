import XCTest
import AVFoundation
import CoreMedia
@testable import QMECore

/// A2 witness: copying an HDR file keeps its tags, mastering display, content light level and Dolby Vision record
/// bit for bit, and decodes nothing (the compressed samples are the source's, byte for byte).
final class HDRCopyTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("qme-hdr-copy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// First compressed sample of the video track (what a copy must not alter).
    private func firstSampleBytes(_ url: URL) async throws -> Data {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var next = output.copyNextSampleBuffer()
        while let candidate = next, CMSampleBufferGetNumSamples(candidate) == 0 { next = output.copyNextSampleBuffer() }
        let buffer = try XCTUnwrap(next)
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
        var data = Data(count: CMBlockBufferGetDataLength(block))
        _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        reader.cancelReading()
        return data
    }

    private func copyAndCompare(_ spec: HDRClipSpec, container: OutputContainer, name: String,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let source = dir.appendingPathComponent("\(name)-src.mov")
        try await makeHDRClip(at: source, spec)
        let out = dir.appendingPathComponent("\(name)-copy.\(container.rawValue)")
        let collector = HDREventCollector()
        let result = try await Pipeline.convert(url: source, recipe: Recipe(container: container, codec: .hevc, copyVideo: true),
                                                destination: out, events: collector.sink)
        XCTAssertTrue(result.videoCopied, file: file, line: line)
        XCTAssertEqual(result.framesWritten, spec.frames, file: file, line: line)

        let a = try await videoFormatDescription(source), b = try await videoFormatDescription(out)
        let tagsA = VideoColorFacts(a), tagsB = VideoColorFacts(b)
        XCTAssertEqual(tagsA, tagsB, "colour tags", file: file, line: line)
        XCTAssertEqual(tagsB.hdrTransfer, spec.transfer, file: file, line: line)
        let metaA = HDRMetadataFacts(a), metaB = HDRMetadataFacts(b)
        XCTAssertEqual(metaB.masteringDisplay, spec.mastering, "mastering display equals the bytes the fixture wrote", file: file, line: line)
        XCTAssertEqual(metaB.contentLight, spec.contentLight, "content light level equals the bytes the fixture wrote", file: file, line: line)
        XCTAssertEqual(metaB.dolbyVisionRecord, metaA.dolbyVisionRecord, "Dolby Vision record bit-equal", file: file, line: line)
        XCTAssertEqual(metaB.dolbyVision != nil, spec.writerInsertsDolbyVision && spec.transfer == .hlg && spec.carrier == .hevcMain10,
                       file: file, line: line)
        // No frame was decoded or re-encoded: the first compressed sample is the source's, byte for byte.
        let sourceBytes = try await firstSampleBytes(source), outBytes = try await firstSampleBytes(out)
        XCTAssertEqual(sourceBytes, outBytes, "compressed sample bytes", file: file, line: line)
        XCTAssertTrue(collector.messages.contains { $0.hasPrefix("No encoder") }, file: file, line: line)
        XCTAssertTrue(collector.messages.contains { $0.contains("bit-identical") }, file: file, line: line)
    }

    func testPQHEVCWithMetadataIsCopiedBitEqual() async throws {
        try await copyAndCompare(HDRClipSpec(carrier: .hevcMain10, transfer: .pq, mastering: hdrMasteringBytes,
                                             contentLight: hdrContentLightBytes), container: .mov, name: "pq")
    }

    func testPQHEVCCopyIntoMP4KeepsTheMetadata() async throws {
        try await copyAndCompare(HDRClipSpec(carrier: .hevcMain10, transfer: .pq, mastering: hdrMasteringBytes,
                                             contentLight: hdrContentLightBytes), container: .mp4, name: "pq-mp4")
    }

    func testHLGHEVCWithDolbyVisionRecordKeepsTheRecord() async throws {
        try await copyAndCompare(HDRClipSpec(carrier: .hevcMain10, transfer: .hlg, mastering: hdrMasteringBytes,
                                             contentLight: hdrContentLightBytes, writerInsertsDolbyVision: true),
                                 container: .mov, name: "hlg-dv")
    }

    func testHLGHEVCWithoutMetadataStaysWithoutMetadata() async throws {
        try await copyAndCompare(HDRClipSpec(carrier: .hevcMain10, transfer: .hlg), container: .mov, name: "hlg-plain")
    }

    func testProResHDRIsCopiedWithItsMetadata() async throws {
        try await copyAndCompare(HDRClipSpec(carrier: .proRes422HQ, transfer: .pq, mastering: hdrMasteringBytes,
                                             contentLight: hdrContentLightBytes), container: .mov, name: "prores-pq")
    }
}

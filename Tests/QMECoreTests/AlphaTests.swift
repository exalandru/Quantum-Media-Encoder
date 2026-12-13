import XCTest
import AVFoundation
import CoreMedia
@testable import QMECore

/// ProRes 4444 alpha: what the current pipeline does with a source that has an alpha channel.
final class AlphaTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qme-alpha-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func formatDescription(_ url: URL) async throws -> CMFormatDescription {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first!
        return try await track.load(.formatDescriptions).first!
    }

    private func containsAlpha(_ fd: CMFormatDescription) -> Bool {
        (CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? NSNumber)?.boolValue ?? false
    }

    private func source(_ name: String, codec: String, alpha: UInt8?) async throws -> URL {
        var spec = ClipSpec(); spec.codec = codec; spec.frames = 6; spec.tags = tags709; spec.alphaValue = alpha
        let u = dir.appendingPathComponent(name)
        try await makeClip(at: u, spec)
        return u
    }

    private var alphaWarning: (String) -> Bool { { $0.contains("alpha channel") } }

    /// Measured: a source with alpha comes out of the 4444 / 4444 XQ encode without it (the output description has no
    /// `ContainsAlphaChannel`), so the job names the loss.
    func testAlphaSourceToProRes4444NamesTheDroppedAlpha() async throws {
        let src = try await source("alpha.mov", codec: "ap4h", alpha: 128)
        let report = try await Pipeline.probe(src)
        XCTAssertTrue(report.hasAlpha)
        for codec in [OutputCodec.proRes4444, .proRes4444XQ, .proRes422HQ, .h264] {
            let container: OutputContainer = codec == .h264 ? .mp4 : .mov
            let out = dir.appendingPathComponent("alpha-\(codec.rawValue).\(container.rawValue)")
            let result = try await Pipeline.convert(url: src, recipe: Recipe(container: container, codec: codec, audio: .none), destination: out)
            if codec == .proRes4444 || codec == .proRes4444XQ {
                XCTAssertTrue(result.warnings.contains(AlphaPolicy.transparencyNotKept), "\(codec): \(result.warnings)")
            } else {
                XCTAssertTrue(result.warnings.contains(where: alphaWarning), "\(codec): \(result.warnings)")
                XCTAssertTrue(result.warnings.contains { $0.contains(codec.displayName) }, "the warning names the output: \(result.warnings)")
            }
            let outFD = try await formatDescription(out)
            XCTAssertFalse(containsAlpha(outFD), "\(codec): the output really has no alpha")
        }
    }

    func testOpaqueSourceHasNoAlphaWarning() async throws {
        let opaque4444 = try await source("opaque.mov", codec: "ap4h", alpha: 255)
        let hq = try await source("hq.mov", codec: "apch", alpha: nil)
        for src in [opaque4444, hq] {
            let report = try await Pipeline.probe(src)
            XCTAssertFalse(report.hasAlpha, src.lastPathComponent)
            let out = dir.appendingPathComponent("o-\(src.lastPathComponent)")
            let result = try await Pipeline.convert(url: src, recipe: Recipe(container: .mov, codec: .proRes4444, audio: .none), destination: out)
            XCTAssertFalse(result.warnings.contains(where: alphaWarning), "\(src.lastPathComponent): \(result.warnings)")
            XCTAssertFalse(result.warnings.contains(AlphaPolicy.transparencyNotKept), "\(src.lastPathComponent): \(result.warnings)")
        }
    }
}

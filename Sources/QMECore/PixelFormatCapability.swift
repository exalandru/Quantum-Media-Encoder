import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// E1 pixel-format capability probe: a REAL measurement. For each candidate
/// (in contract order) it encodes one frame to a temporary file, finishes the
/// writer, checks it completed, reads the file back and compares codec +
/// stream pixel format against the candidate. The first candidate that is
/// proven end to end wins; the result is cached per codec and bit depth for the process.
enum PixelFormatCapability {
    /// A codec at a bit depth (8 unless the recipe says 10).
    private struct Key: Hashable {
        let codec: OutputCodec
        let bitDepth: Int
    }
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var winners: [Key: PixelFormatCandidate] = [:]
        func get(_ key: Key) -> PixelFormatCandidate? {
            lock.lock(); defer { lock.unlock() }
            return winners[key]
        }
        func set(_ key: Key, _ value: PixelFormatCandidate) {
            lock.lock(); defer { lock.unlock() }
            winners[key] = value
        }
        func clear() {
            lock.lock(); defer { lock.unlock() }
            winners.removeAll()
        }
    }
    private static let cache = Cache()

    /// Probe edge. Large enough for the hardware HEVC/H.264 encoders.
    private static let probeWidth = 256
    private static let probeHeight = 144

    /// Number of real encode attempts made in this process (test witness for
    /// the per-codec cache).
    private static let attemptCounter = Counter()
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        func read() -> Int { lock.lock(); defer { lock.unlock() }; return value }
    }
    static var encodeAttempts: Int { attemptCounter.read() }

    static func measure(codec: OutputCodec, bitDepth: Int? = nil) async throws -> PixelFormatCandidate {
        let key = Key(codec: codec, bitDepth: bitDepth ?? 8)
        if let cached = cache.get(key) { return cached }
        let winner = try await measureUncached(codec: codec, bitDepth: bitDepth,
                                               candidates: codec.candidatePixelFormats(bitDepth: bitDepth))
        cache.set(key, winner)
        return winner
    }

    /// Walks `candidates` in order; the first one proven end to end wins.
    /// Typed error when none is. (`candidates` is injectable for tests only.)
    static func measureUncached(codec: OutputCodec, bitDepth: Int? = nil,
                                candidates: [PixelFormatCandidate]) async throws -> PixelFormatCandidate {
        for candidate in candidates where await proves(candidate: candidate, codec: codec, bitDepth: bitDepth) {
            return candidate
        }
        throw PipelineError.pixelFormatUnsupported(codec: codec.rawValue, candidates: candidates.map(\.label))
    }

    /// Drops the cache (tests only).
    static func resetCache() { cache.clear() }

    private static func proves(candidate: PixelFormatCandidate, codec: OutputCodec, bitDepth: Int?) async -> Bool {
        attemptCounter.increment()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("qme-probe-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        // HEVC at 10 bit is measured the way it is written: Main10, PQ / BT.2020 tags, no Dolby Vision record.
        let tenBit = codec == .hevc && bitDepth == 10
        var settings: [String: Any] = [
            AVVideoCodecKey: codec.fourcc,
            AVVideoWidthKey: probeWidth,
            AVVideoHeightKey: probeHeight,
        ]
        if tenBit {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
            settings[AVVideoCompressionPropertiesKey] = HDROutput.compressionProperties(
                codec: codec, bitDepth: bitDepth, hdr: true, mastering: nil, contentLight: nil)
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        guard let sample = makeSample(format: candidate.osType, hdr: tenBit) else {
            writer.cancelWriting()
            return false
        }
        var waited = 0
        while !input.isReadyForMoreMediaData && waited < 2000 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
        guard input.append(sample) else {
            writer.cancelWriting()
            return false
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 30))
        await writer.finishWriting()
        guard writer.status == .completed else { return false }

        // Read back from disk: codec + stream pixel format.
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let formats = try? await track.load(.formatDescriptions),
              let fd = formats.first else { return false }
        let facts = EncodedVideoFacts(fd)
        guard facts.codec == codec.fourcc, facts.chroma == candidate.chroma else { return false }
        // H.264/HEVC state their bit depth in the codec configuration record;
        // ProRes does not (fixed by the profile), so only the chroma family is checked there.
        if codec == .h264 || codec == .hevc, facts.bitDepth != candidate.bitDepth { return false }
        let segments = (try? await track.load(.segments)) ?? []
        return presentedSamples(of: track, segments: segments)?.frameCount == 1
    }

    private static func makeSample(format: OSType, hdr: Bool) -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, probeWidth, probeHeight, format,
                                  attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pb = pixelBuffer else { return nil }
        if hdr {
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        var formatDescription: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &formatDescription) == noErr,
              let fd = formatDescription else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sample) == noErr
        else { return nil }
        return sample
    }
}

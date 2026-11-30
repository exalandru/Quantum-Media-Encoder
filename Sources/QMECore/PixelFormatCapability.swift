import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// E1 pixel-format capability probe: a REAL measurement. For each candidate
/// (in contract order) it encodes one frame to a temporary file, finishes the
/// writer, checks it completed, reads the file back and compares codec +
/// stream pixel format against the candidate. The first candidate that is
/// proven end to end wins; the result is cached per codec for the process.
enum PixelFormatCapability {
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var winners: [OutputCodec: PixelFormatCandidate] = [:]
        func get(_ codec: OutputCodec) -> PixelFormatCandidate? {
            lock.lock(); defer { lock.unlock() }
            return winners[codec]
        }
        func set(_ codec: OutputCodec, _ value: PixelFormatCandidate) {
            lock.lock(); defer { lock.unlock() }
            winners[codec] = value
        }
        func clear(_ codec: OutputCodec) {
            lock.lock(); defer { lock.unlock() }
            winners[codec] = nil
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

    static func measure(codec: OutputCodec) async throws -> PixelFormatCandidate {
        if let cached = cache.get(codec) { return cached }
        let winner = try await measureUncached(codec: codec, candidates: codec.candidatePixelFormats)
        cache.set(codec, winner)
        return winner
    }

    /// Walks `candidates` in order; the first one proven end to end wins.
    /// Typed error when none is. (`candidates` is injectable for tests only.)
    static func measureUncached(codec: OutputCodec, candidates: [PixelFormatCandidate]) async throws -> PixelFormatCandidate {
        for candidate in candidates where await proves(candidate: candidate, codec: codec) {
            return candidate
        }
        throw PipelineError.pixelFormatUnsupported(codec: codec.rawValue, candidates: candidates.map(\.label))
    }

    /// Drops the cache (tests only).
    static func resetCache() {
        for codec in OutputCodec.allCases { cache.clear(codec) }
    }

    private static func proves(candidate: PixelFormatCandidate, codec: OutputCodec) async -> Bool {
        attemptCounter.increment()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("qme-probe-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec.fourcc,
            AVVideoWidthKey: probeWidth,
            AVVideoHeightKey: probeHeight,
        ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        guard let sample = makeSample(format: candidate.osType) else {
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

    private static func makeSample(format: OSType) -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, probeWidth, probeHeight, format,
                                  attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pb = pixelBuffer else { return nil }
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

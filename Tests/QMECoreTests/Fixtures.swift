import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
@testable import QMECore

/// Synthesized fixtures (AVAssetWriter, no external files) and read-back helpers.
enum AudioKind { case aac, pcm, ima4 }

struct ClipSpec {
    var codec = "apch"
    var fileType: AVFileType = .mov
    var frames = 30
    var fps: Int32 = 30
    var width = 160
    var height = 96
    /// Video PTS offset on the source timeline (the writer session starts at 0).
    var videoOffset = 0.0
    var reorder = false
    /// Partial tags are allowed (nil per field); the fixture writes only the set ones.
    var tags: (primaries: String?, transfer: String?, matrix: String?)? = nil
    var audio: AudioKind? = nil
    var optimizeForNetwork = false
    /// `kCVImageBufferChromaLocation_*` attached to every source frame (the encoder may write it into the file).
    var chromaLocation: String? = nil
}

let tags709 = (primaries: AVVideoColorPrimaries_ITU_R_709_2,
               transfer: AVVideoTransferFunction_ITU_R_709_2,
               matrix: AVVideoYCbCrMatrix_ITU_R_709_2)

struct FixtureError: Error { var message: String }

private func makeVideoSample(index: Int, spec: ClipSpec) throws -> CMSampleBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
    guard CVPixelBufferCreate(kCFAllocatorDefault, spec.width, spec.height, kCVPixelFormatType_32BGRA,
                              attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess, let pb = pixelBuffer
    else { throw FixtureError(message: "pixel buffer") }
    CVPixelBufferLockBaseAddress(pb, [])
    if let base = CVPixelBufferGetBaseAddress(pb) {
        memset(base, Int32((index * 7) % 256), CVPixelBufferGetBytesPerRow(pb) * spec.height)
    }
    CVPixelBufferUnlockBaseAddress(pb, [])
    if let loc = spec.chromaLocation {
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, loc as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey, loc as CFString, .shouldPropagate)
    }
    var fd: CMFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd)
    guard let fd else { throw FixtureError(message: "format description") }
    let pts = CMTimeAdd(CMTime(value: CMTimeValue(index), timescale: spec.fps),
                        CMTime(seconds: spec.videoOffset, preferredTimescale: 600))
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: spec.fps),
                                    presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true,
                                       makeDataReadyCallback: nil, refcon: nil, formatDescription: fd,
                                       sampleTiming: &timing, sampleBufferOut: &sample)
    guard let sample else { throw FixtureError(message: "sample buffer") }
    return sample
}

private let pcmRate = 48_000.0

private func makePCMSample(startFrame: Int, frames: Int) throws -> CMSampleBuffer {
    var asbd = AudioStreamBasicDescription(
        mSampleRate: pcmRate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
        mBitsPerChannel: 16, mReserved: 0)
    var fd: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                   magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
    guard let fd else { throw FixtureError(message: "audio format description") }
    var samples = [Int16](repeating: 0, count: frames)
    for i in 0..<frames {
        samples[i] = Int16(8000 * sin(2 * Double.pi * 440 * Double(startFrame + i) / pcmRate))
    }
    let length = frames * 2
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                       blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                       dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag,
                                       blockBufferOut: &block)
    guard let block else { throw FixtureError(message: "block buffer") }
    samples.withUnsafeBytes {
        _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: length)
    }
    var sample: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fd, sampleCount: frames,
        presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: Int32(pcmRate)),
        packetDescriptions: nil, sampleBufferOut: &sample)
    guard let sample else { throw FixtureError(message: "audio sample buffer") }
    return sample
}

/// Writes a clip (video + optional audio) with a ready-driven pump.
func makeClip(at url: URL, _ spec: ClipSpec = ClipSpec()) async throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: spec.fileType)
    writer.shouldOptimizeForNetworkUse = spec.optimizeForNetwork
    var settings: [String: Any] = [
        AVVideoCodecKey: spec.codec, AVVideoWidthKey: spec.width, AVVideoHeightKey: spec.height,
    ]
    if spec.codec == "avc1" {
        settings[AVVideoCompressionPropertiesKey] = [AVVideoAllowFrameReorderingKey: spec.reorder]
    }
    if let t = spec.tags {
        var colorProps: [String: Any] = [:]
        if let p = t.primaries { colorProps[AVVideoColorPrimariesKey] = p }
        if let tr = t.transfer { colorProps[AVVideoTransferFunctionKey] = tr }
        if let m = t.matrix { colorProps[AVVideoYCbCrMatrixKey] = m }
        if !colorProps.isEmpty {
            // AVAssetWriter requires all three color keys unless the
            // log-transfer-function key is present; pass it to allow partial sets.
            if colorProps.count < 3 { colorProps["LogTransferFunction"] = "1" }
            settings[AVVideoColorPropertiesKey] = colorProps
        }
    }
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    guard writer.canAdd(video) else { throw FixtureError(message: "cannot add fixture video input") }
    writer.add(video)

    var audio: AVAssetWriterInput?
    if let kind = spec.audio {
        let audioSettings: [String: Any]
        switch kind {
        case .aac:
            audioSettings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: pcmRate,
                             AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
        case .ima4:
            // Writable into MOV, refused by the MP4 writer (measured with canAdd).
            audioSettings = [AVFormatIDKey: kAudioFormatAppleIMA4, AVSampleRateKey: pcmRate,
                             AVNumberOfChannelsKey: 1]
        case .pcm:
            audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: pcmRate,
                             AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                             AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        guard writer.canAdd(input) else { throw FixtureError(message: "cannot add fixture audio input") }
        writer.add(input)
        audio = input
    }

    guard writer.startWriting() else { throw FixtureError(message: "start: \(String(describing: writer.error))") }
    writer.startSession(atSourceTime: .zero)

    // Pump: whichever input is ready gets its next sample, so neither the video
    // nor the audio input can starve the other (the writer interleaves by
    // buffering and only reports "not ready" for the input that is ahead).
    let totalAudioFrames = Int(Double(spec.frames) / Double(spec.fps) * pcmRate)
    var audioFrame = 0
    var videoIndex = 0
    var idle = 0
    while videoIndex < spec.frames || (audio != nil && audioFrame < totalAudioFrames) {
        if writer.status == .failed { throw FixtureError(message: "writer failed: \(String(describing: writer.error))") }
        var progressed = false
        if videoIndex < spec.frames, video.isReadyForMoreMediaData {
            guard video.append(try makeVideoSample(index: videoIndex, spec: spec)) else {
                throw FixtureError(message: "video append: \(String(describing: writer.error))")
            }
            videoIndex += 1
            progressed = true
            // Finish an input as soon as its data is done: the writer holds the
            // other input back until the lagging one is finished.
            if videoIndex == spec.frames { video.markAsFinished() }
        }
        if let audio, audioFrame < totalAudioFrames, audio.isReadyForMoreMediaData {
            let n = min(1024, totalAudioFrames - audioFrame)
            guard audio.append(try makePCMSample(startFrame: audioFrame, frames: n)) else {
                throw FixtureError(message: "audio append: \(String(describing: writer.error))")
            }
            audioFrame += n
            progressed = true
            if audioFrame == totalAudioFrames { audio.markAsFinished() }
        }
        if progressed { idle = 0 } else {
            try await Task.sleep(nanoseconds: 1_000_000)
            idle += 1
            if idle > 20_000 { throw FixtureError(message: "writer inputs never became ready") }
        }
    }
    await writer.finishWriting()
    guard writer.status == .completed else {
        throw FixtureError(message: "fixture finish: \(String(describing: writer.error))")
    }
    // Measured: with shouldOptimizeForNetworkUse the writer leaves a `<name>.sb-…`
    // sidecar next to the finished file for as long as the writer object lives
    // (the engine never sets that flag). It is the fixture's own residue, not an
    // engine output, so the fixture removes it to keep "directory unchanged"
    // oracles exact.
    let prefix = url.lastPathComponent + ".sb-"
    let parent = url.deletingLastPathComponent()
    for name in listing(parent) where name.hasPrefix(prefix) {
        try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
    }
}

/// Facts read back from a file, independent of the engine's verification.
struct MediaFacts {
    var videoPTS: [Double]
    var videoTrackDuration: Double
    var video: EncodedVideoFacts
    var tags: VideoColorFacts
    var audioTrackCount: Int
    var audioDuration: Double?
    var audioCodec: String?
    var contentStart: Double
}

func readFacts(_ url: URL) async throws -> MediaFacts {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw FixtureError(message: "no video track in \(url.lastPathComponent)")
    }
    let (formats, range) = try await track.load(.formatDescriptions, .timeRange)
    guard let fd = formats.first else { throw FixtureError(message: "no format description") }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var pts: [Double] = []
    while let buffer = output.copyNextSampleBuffer() {
        if CMSampleBufferGetNumSamples(buffer) > 0 { pts.append(CMSampleBufferGetPresentationTimeStamp(buffer).seconds) }
    }
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    var audioDuration: Double?
    var audioCodec: String?
    if let a = audioTracks.first {
        let (aFormats, aRange) = try await a.load(.formatDescriptions, .timeRange)
        audioDuration = aRange.duration.seconds
        audioCodec = aFormats.first.map { fourccString(CMFormatDescriptionGetMediaSubType($0)) }
    }
    return MediaFacts(videoPTS: pts.sorted(), videoTrackDuration: range.duration.seconds,
                      video: EncodedVideoFacts(fd), tags: VideoColorFacts(fd), audioTrackCount: audioTracks.count,
                      audioDuration: audioDuration, audioCodec: audioCodec,
                      contentStart: try await QMECore.contentStart(of: track).seconds)
}

/// Names of the entries in a directory (the "no new file" oracle).
func listing(_ dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
}

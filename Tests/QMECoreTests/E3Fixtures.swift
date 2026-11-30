import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import AudioToolbox
@testable import QMECore

/// E3 fixtures: clips with ARBITRARY presentation times (exact rational), optional
/// GOP structure, and multi-channel / multi-rate PCM or AAC audio. Frame i is a flat
/// gray of level (i * 7) % 256, so a decoded frame names its source frame.

struct TimedAudio {
    var rate = 48_000
    var channels = 1
    var seconds = 3.0
    var aac = false
    /// Write the audio as Apple IMA4 (64-frame packets) instead of PCM / AAC.
    var ima4 = false
    /// Raw format id override (a deliberately undecodable codec). Samples are junk bytes.
    var bogusFourCC: String? = nil
}

struct TimedClipSpec {
    var pts: [CMTime]
    var durations: [CMTime]
    var codec = "avc1"
    var fileType: AVFileType = .mov
    var width = 160
    var height = 96
    var reorder = false
    var keyInterval: Int? = nil
    var audio: TimedAudio? = nil
    /// Added to every frame's level (a different picture with the same structure).
    var levelShift = 0

    /// `count` frames at a constant rate num/den.
    static func cfr(count: Int, num: Int32, den: Int32) -> TimedClipSpec {
        TimedClipSpec(pts: (0..<count).map { CMTime(value: CMTimeValue($0) * CMTimeValue(den), timescale: num) },
                      durations: Array(repeating: CMTime(value: CMTimeValue(den), timescale: num), count: count))
    }

    /// 1/30 s frames, every 7th one 1/15 s (timescale 600).
    static func vfr(count: Int) -> TimedClipSpec {
        var pts: [CMTime] = [], durations: [CMTime] = []
        var t: Int64 = 0
        for i in 0..<count {
            let d: Int64 = i % 7 == 6 ? 40 : 20
            pts.append(CMTime(value: t, timescale: 600))
            durations.append(CMTime(value: d, timescale: 600))
            t += d
        }
        return TimedClipSpec(pts: pts, durations: durations)
    }

    var end: CMTime { exactSum(pts.last!, durations.last!) }
}

func levelOf(frame index: Int) -> Int { (index * 7) % 256 }

private func channelLayoutData(channels: Int) -> Data {
    var layout = AudioChannelLayout()
    switch channels {
    case 1: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
    case 2: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
    case 6: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A
    case 8: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_7_1_A
    default: layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
    }
    return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
}

private func makeTimedPCM(startFrame: Int, frames: Int, audio: TimedAudio) throws -> CMSampleBuffer {
    var asbd = AudioStreamBasicDescription(
        mSampleRate: Double(audio.rate), mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        mBytesPerPacket: UInt32(2 * audio.channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * audio.channels),
        mChannelsPerFrame: UInt32(audio.channels), mBitsPerChannel: 16, mReserved: 0)
    var layout = channelLayoutData(channels: audio.channels)
    var fd: CMAudioFormatDescription?
    layout.withUnsafeMutableBytes { raw in
        _ = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: raw.count,
            layout: raw.baseAddress!.assumingMemoryBound(to: AudioChannelLayout.self), magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
    }
    guard let fd else { throw FixtureError(message: "audio format description") }
    var samples = [Int16](repeating: 0, count: frames * audio.channels)
    for i in 0..<frames {
        for c in 0..<audio.channels {
            samples[i * audio.channels + c] = Int16(6000 * sin(2 * Double.pi * 220 * Double(c + 1) * Double(startFrame + i) / Double(audio.rate)))
        }
    }
    let length = samples.count * 2
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                       blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                       dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    guard let block else { throw FixtureError(message: "block buffer") }
    samples.withUnsafeBytes {
        _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
    }
    var sample: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fd, sampleCount: frames,
        presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: Int32(audio.rate)),
        packetDescriptions: nil, sampleBufferOut: &sample)
    guard let sample else { throw FixtureError(message: "audio sample buffer") }
    return sample
}

/// Junk "compressed" audio in a format nobody can decode (passthrough-written).
private func makeBogusAudio(startFrame: Int, frames: Int, audio: TimedAudio, fourcc: String) throws -> CMSampleBuffer {
    let id = fourcc.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    var asbd = AudioStreamBasicDescription(
        mSampleRate: Double(audio.rate), mFormatID: id, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
        mBytesPerFrame: 0, mChannelsPerFrame: UInt32(audio.channels), mBitsPerChannel: 0, mReserved: 0)
    var fd: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                   magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
    guard let fd else { throw FixtureError(message: "bogus format description") }
    let packets = max(frames / 1024, 1)
    let bytesPerPacket = 16
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: packets * bytesPerPacket,
                                       blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                       dataLength: packets * bytesPerPacket, flags: kCMBlockBufferAssureMemoryNowFlag,
                                       blockBufferOut: &block)
    guard let block else { throw FixtureError(message: "bogus block") }
    var descriptions = (0..<packets).map { AudioStreamPacketDescription(mStartOffset: Int64($0 * bytesPerPacket), mVariableFramesInPacket: 0, mDataByteSize: UInt32(bytesPerPacket)) }
    var sample: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fd, sampleCount: packets,
        presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: Int32(audio.rate)),
        packetDescriptions: &descriptions, sampleBufferOut: &sample)
    guard let sample else { throw FixtureError(message: "bogus sample") }
    return sample
}

func makeTimedClip(at url: URL, _ spec: TimedClipSpec) async throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: spec.fileType)
    var compression: [String: Any] = [:]
    if spec.codec == "avc1" {
        compression[AVVideoAllowFrameReorderingKey] = spec.reorder
        if let k = spec.keyInterval { compression[AVVideoMaxKeyFrameIntervalKey] = k }
    }
    if spec.codec == "hvc1", let k = spec.keyInterval { compression[AVVideoMaxKeyFrameIntervalKey] = k }
    var settings: [String: Any] = [AVVideoCodecKey: spec.codec, AVVideoWidthKey: spec.width, AVVideoHeightKey: spec.height]
    if !compression.isEmpty { settings[AVVideoCompressionPropertiesKey] = compression }
    settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: tags709.primaries,
                                           AVVideoTransferFunctionKey: tags709.transfer,
                                           AVVideoYCbCrMatrixKey: tags709.matrix]
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    // Keep the exact rational times (24000/1001 …) instead of the writer's default media timescale.
    video.mediaTimeScale = spec.pts.map(\.timescale).max() ?? 600
    guard writer.canAdd(video) else { throw FixtureError(message: "cannot add fixture video input") }
    writer.add(video)

    var audioInput: AVAssetWriterInput?
    var audioFramesTotal = 0
    if let a = spec.audio {
        audioFramesTotal = Int(a.seconds * Double(a.rate))
        let input: AVAssetWriterInput
        if let bogus = a.bogusFourCC {
            let id = bogus.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            var asbd = AudioStreamBasicDescription(mSampleRate: Double(a.rate), mFormatID: id, mFormatFlags: 0, mBytesPerPacket: 0,
                                                   mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(a.channels),
                                                   mBitsPerChannel: 0, mReserved: 0)
            var fd: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
            input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fd)
        } else if a.ima4 {
            input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatAppleIMA4, AVSampleRateKey: a.rate, AVNumberOfChannelsKey: a.channels])
        } else if a.aac {
            input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: a.rate, AVNumberOfChannelsKey: a.channels,
                AVChannelLayoutKey: channelLayoutData(channels: a.channels), AVEncoderBitRateKey: 64_000 * a.channels])
        } else {
            input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: a.rate, AVNumberOfChannelsKey: a.channels,
                AVChannelLayoutKey: channelLayoutData(channels: a.channels),
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false])
        }
        guard writer.canAdd(input) else { throw FixtureError(message: "cannot add fixture audio input (\(a))") }
        writer.add(input)
        audioInput = input
    }
    guard writer.startWriting() else { throw FixtureError(message: "start: \(String(describing: writer.error))") }
    writer.startSession(atSourceTime: .zero)

    func videoSample(_ index: Int) throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, spec.width, spec.height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess,
              let pb = pixelBuffer else { throw FixtureError(message: "pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        memset(CVPixelBufferGetBaseAddress(pb), Int32((levelOf(frame: index) + spec.levelShift) % 256), CVPixelBufferGetBytesPerRow(pb) * spec.height)
        CVPixelBufferUnlockBaseAddress(pb, [])
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, tags709.primaries as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, tags709.transfer as CFString, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, tags709.matrix as CFString, .shouldPropagate)
        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd)
        var timing = CMSampleTimingInfo(duration: spec.durations[index], presentationTimeStamp: spec.pts[index], decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard let fd, CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample
        else { throw FixtureError(message: "sample buffer") }
        return sample
    }

    var videoIndex = 0, audioFrame = 0, idle = 0
    while videoIndex < spec.pts.count || (audioInput != nil && audioFrame < audioFramesTotal) {
        if writer.status == .failed { throw FixtureError(message: "writer failed: \(String(describing: writer.error))") }
        var progressed = false
        if videoIndex < spec.pts.count, video.isReadyForMoreMediaData {
            guard video.append(try videoSample(videoIndex)) else {
                throw FixtureError(message: "video append: \(String(describing: writer.error))")
            }
            videoIndex += 1
            progressed = true
            if videoIndex == spec.pts.count { video.markAsFinished() }
        }
        if let audioInput, let a = spec.audio, audioFrame < audioFramesTotal, audioInput.isReadyForMoreMediaData {
            let n = min(4096, audioFramesTotal - audioFrame)
            let buffer = a.bogusFourCC != nil
                ? try makeBogusAudio(startFrame: audioFrame, frames: n, audio: a, fourcc: a.bogusFourCC!)
                : try makeTimedPCM(startFrame: audioFrame, frames: n, audio: a)
            guard audioInput.append(buffer) else { throw FixtureError(message: "audio append: \(String(describing: writer.error))") }
            audioFrame += n
            progressed = true
            if audioFrame >= audioFramesTotal { audioInput.markAsFinished() }
        }
        if progressed { idle = 0 } else {
            try await Task.sleep(nanoseconds: 1_000_000)
            idle += 1
            if idle > 20_000 { throw FixtureError(message: "writer inputs never became ready") }
        }
    }
    await writer.finishWriting()
    guard writer.status == .completed else { throw FixtureError(message: "fixture finish: \(String(describing: writer.error))") }
}

// MARK: - Read-back helpers (independent of the engine's own verification)

/// Decoded luma (0…255 full-scale equivalent of the flat BGRA level) and PTS of every frame, sorted by PTS.
func decodedFrames(_ url: URL) async throws -> [(pts: CMTime, level: Int)] {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw FixtureError(message: "no video") }
    let reader = try AVAssetReader(asset: asset)
    // Start at the first real content: over a leading empty edit the decoder synthesizes a frame at t = 0.
    let range = try await track.load(.timeRange)
    let start = try await QMECore.contentStart(of: track)
    reader.timeRange = CMTimeRange(start: start, end: range.end)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    reader.add(output)
    reader.startReading()
    var frames: [(CMTime, Int)] = []
    while let buffer = output.copyNextSampleBuffer() {
        guard CMSampleBufferGetNumSamples(buffer) > 0, let image = CMSampleBufferGetImageBuffer(buffer) else { continue }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let y = Int(base[(CVPixelBufferGetHeight(image) / 2) * stride + CVPixelBufferGetWidth(image) / 2])
        CVPixelBufferUnlockBaseAddress(image, .readOnly)
        // Video range: Y = 16 + 219 * L / 255.
        frames.append((CMSampleBufferGetPresentationTimeStamp(buffer), Int((Double(y - 16) * 255.0 / 219.0).rounded())))
    }
    guard reader.status == .completed else { throw FixtureError(message: "decode did not complete: \(String(describing: reader.error))") }
    return frames.sorted { CMTimeCompare($0.0, $1.0) < 0 }.map { (pts: $0.0, level: $0.1) }
}

/// Which fixture frame index a decoded level names (nearest of the 0…255 range).
func frameIndex(forLevel level: Int, among count: Int) -> Int {
    (0..<count).min { abs(levelOf(frame: $0) - level) < abs(levelOf(frame: $1) - level) }!
}

/// Compressed packets of a track's first track of `type` as separate byte strings
/// (a reader buffer can carry many audio packets; they are split by sample size).
func compressedPackets(_ url: URL, type: AVMediaType) async throws -> [Data] {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: type).first else { throw FixtureError(message: "no \(type.rawValue) track") }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var packets: [Data] = []
    while let buffer = output.copyNextSampleBuffer() {
        let n = CMSampleBufferGetNumSamples(buffer)
        guard n > 0, let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
        var sizes = [Int](repeating: 0, count: n)
        var needed = 0
        CMSampleBufferGetSampleSizeArray(buffer, entryCount: n, arrayToFill: &sizes, entriesNeededOut: &needed)
        if needed == 1 && n > 1 { sizes = Array(repeating: sizes[0], count: n) }
        var offset = 0
        for size in sizes {
            var data = Data(count: size)
            data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: size, destination: $0.baseAddress!) }
            packets.append(data)
            offset += size
        }
    }
    guard reader.status == .completed else { throw FixtureError(message: "packet read did not complete") }
    return packets
}

/// Decoded audio frames of the first audio track, and the rate / channel count of the decoded stream.
func decodedAudio(_ url: URL) async throws -> (frames: Int, rate: Double, channels: Int, codec: String) {
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw FixtureError(message: "no audio track") }
    let fd = try await track.load(.formatDescriptions).first!
    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)!.pointee
    let counted = try AudioPlanner.decodedFrameCount(of: track, in: asset)
    return (counted.frames, asbd.mSampleRate, Int(asbd.mChannelsPerFrame), fourccString(CMFormatDescriptionGetMediaSubType(fd)))
}

/// Writes a measurement line the report quotes (grep "E3-MEASURE" in the test log).
func e3Measure(_ name: String, _ value: String) {
    print("E3-MEASURE \(name): \(value)")
}

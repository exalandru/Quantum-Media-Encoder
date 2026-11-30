import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import AudioToolbox

/// A/V sync witness: a synthesized variable-frame-rate clip with known events,
/// and the measurement of those events in any output. Each event is one white
/// flash frame in the video AND a 10 ms 1 kHz beep in the audio, both starting at
/// the same source time; the flash lasts two source frames (>= 1/15 s) so that
/// no supported output rate can step over it. Used by the test suite (60 s) and by
/// `qmebench syncwitness` (30 min); it is a self-check of the engine, not a
/// product feature.
public enum SyncWitness {
    public struct SyncError: Error, CustomStringConvertible {
        public var description: String
        init(_ description: String) { self.description = description }
    }

    static let width = 160, height = 96
    static let audioRate = 48_000
    static let timescale: Int32 = 600
    static let grayLevel: UInt8 = 60

    /// Frame durations in ticks of 1/600 s: 1/30 s (20), every 7th frame 1/15 s (40).
    static func frameTicks(_ index: Int) -> Int64 { index % 7 == 6 ? 40 : 20 }

    /// Presentation ticks of every frame covering `seconds`.
    static func schedule(seconds: Double) -> [Int64] {
        var times: [Int64] = []
        var t: Int64 = 0
        var i = 0
        while Double(t) / Double(timescale) < seconds {
            times.append(t)
            t += frameTicks(i)
            i += 1
        }
        return times
    }

    /// Frame indices carrying the events: spread over the clip, and deliberately
    /// not aligned to any output frame grid (the offsets differ per event).
    static func eventFrames(frameCount: Int, events: Int) -> [Int] {
        (0..<events).map { i in
            let base = (i + 1) * frameCount / (events + 1)
            return base + (i * 3) % 5
        }
    }

    /// Synthesizes the clip (H.264 + AAC, MOV) and returns the event times in seconds.
    public static func synthesize(to url: URL, seconds: Double, events: Int = 10) async throws -> [Double] {
        let times = schedule(seconds: seconds)
        let flashFrames = Set(eventFrames(frameCount: times.count, events: events))
        let eventTimes = flashFrames.sorted().map { Double(times[$0]) / Double(timescale) }

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: "avc1", AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false],
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: audioRate, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000])
        guard writer.canAdd(video), writer.canAdd(audio) else { throw SyncError("cannot add synthesis inputs") }
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw SyncError("start: \(String(describing: writer.error))") }
        writer.startSession(atSourceTime: .zero)

        func pixelBuffer(level: UInt8) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
                  let buffer else { throw SyncError("pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(level), CVPixelBufferGetBytesPerRow(buffer) * height)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            return buffer
        }
        let gray = try pixelBuffer(level: grayLevel), white = try pixelBuffer(level: 255)
        func videoSample(_ index: Int) throws -> CMSampleBuffer {
            let image = (flashFrames.contains(index) || flashFrames.contains(index - 1)) ? white : gray
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &fd)
            var timing = CMSampleTimingInfo(duration: CMTime(value: frameTicks(index), timescale: timescale),
                                            presentationTimeStamp: CMTime(value: times[index], timescale: timescale),
                                            decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            guard let fd, CMSampleBufferCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: image, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample
            else { throw SyncError("video sample") }
            return sample
        }

        // Beeps: 10 ms of 1 kHz at 0.8 FS starting at each event time (sample exact).
        let beepStarts = eventTimes.map { Int(($0 * Double(audioRate)).rounded()) }
        let beepLength = audioRate / 100
        func pcmSample(start: Int, count: Int) throws -> CMSampleBuffer {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Double(audioRate), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
                mBitsPerChannel: 16, mReserved: 0)
            var fd: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
            var samples = [Int16](repeating: 0, count: count)
            for b in beepStarts where b < start + count && b + beepLength > start {
                for n in max(b, start)..<min(b + beepLength, start + count) {
                    samples[n - start] = Int16(0.8 * 32767 * sin(2 * Double.pi * 1000 * Double(n - b) / Double(audioRate)))
                }
            }
            let length = count * 2
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                               blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                               dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            guard let block, let fd else { throw SyncError("audio block") }
            samples.withUnsafeBytes {
                _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
            }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fd, sampleCount: count,
                presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: Int32(audioRate)),
                packetDescriptions: nil, sampleBufferOut: &sample)
            guard let sample else { throw SyncError("audio sample") }
            return sample
        }

        let totalAudio = Int((Double(times.last! + frameTicks(times.count - 1)) / Double(timescale) * Double(audioRate)).rounded())
        var videoIndex = 0, audioFrame = 0, idle = 0
        while videoIndex < times.count || audioFrame < totalAudio {
            if writer.status == .failed { throw SyncError("writer failed: \(String(describing: writer.error))") }
            var progressed = false
            if videoIndex < times.count, video.isReadyForMoreMediaData {
                guard video.append(try videoSample(videoIndex)) else { throw SyncError("video append: \(String(describing: writer.error))") }
                videoIndex += 1
                progressed = true
                if videoIndex == times.count { video.markAsFinished() }
            }
            if audioFrame < totalAudio, audio.isReadyForMoreMediaData {
                let n = min(4096, totalAudio - audioFrame)
                guard audio.append(try pcmSample(start: audioFrame, count: n)) else { throw SyncError("audio append: \(String(describing: writer.error))") }
                audioFrame += n
                progressed = true
                if audioFrame == totalAudio { audio.markAsFinished() }
            }
            if progressed { idle = 0 } else {
                try await Task.sleep(nanoseconds: 1_000_000)
                idle += 1
                if idle > 20_000 { throw SyncError("writer inputs never became ready") }
            }
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw SyncError("finish: \(String(describing: writer.error))") }
        return eventTimes
    }

    /// Where the events are in a file: flash frames (first frame of each bright
    /// run) and beep onsets, both in seconds on the file's own timeline.
    public struct Measurement: Sendable {
        public var flashes: [Double]
        public var beeps: [Double]
    }

    public static func measure(url: URL) async throws -> Measurement {
        let asset = AVURLAsset(url: url)
        guard let vtrack = try await asset.loadTracks(withMediaType: .video).first,
              let atrack = try await asset.loadTracks(withMediaType: .audio).first else {
            throw SyncError("the file needs one video and one audio track")
        }
        // Flashes: mean luma of a few pixels per frame, bright run starts.
        var flashes: [Double] = []
        do {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: vtrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            reader.add(output)
            guard reader.startReading() else { throw SyncError("video read: \(String(describing: reader.error))") }
            var frames: [(Double, Bool)] = []
            while let buffer = output.copyNextSampleBuffer() {
                guard CMSampleBufferGetNumSamples(buffer) > 0, let image = CMSampleBufferGetImageBuffer(buffer) else { continue }
                CVPixelBufferLockBaseAddress(image, .readOnly)
                let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
                let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
                var sum = 0, n = 0
                for y in stride(from: 8, to: height - 8, by: 16) {
                    for x in stride(from: 8, to: width - 8, by: 16) { sum += Int(base[y * rowBytes + x]); n += 1 }
                }
                CVPixelBufferUnlockBaseAddress(image, .readOnly)
                frames.append((CMSampleBufferGetPresentationTimeStamp(buffer).seconds, sum / max(n, 1) > 150))
            }
            guard reader.status == .completed else { throw SyncError("video read did not complete") }
            frames.sort { $0.0 < $1.0 }
            var previous = false
            for (t, bright) in frames {
                if bright && !previous { flashes.append(t) }
                previous = bright
            }
        }
        // Beeps: first sample above the threshold after at least 100 ms below it, with the
        // sub-sample onset recovered from that sample's value (the burst is a known 1 kHz
        // sine: v = A sin(2π f τ), so the onset is τ earlier than the sample).
        var beeps: [Double] = []
        do {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: atrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: 1])
            reader.add(output)
            guard reader.startReading() else { throw SyncError("audio read: \(String(describing: reader.error))") }
            let amplitude = 0.8 * 32767.0
            var lastLoud = -Double.infinity
            while let buffer = output.copyNextSampleBuffer() {
                let n = CMSampleBufferGetNumSamples(buffer)
                guard n > 0, let block = CMSampleBufferGetDataBuffer(buffer),
                      let fd = CMSampleBufferGetFormatDescription(buffer),
                      let rate = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee.mSampleRate else { continue }
                var data = [Int16](repeating: 0, count: n)
                data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 2, destination: $0.baseAddress!) }
                let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                for (i, value) in data.enumerated() where abs(Int(value)) > 1_500 {
                    let t = start + Double(i) / rate
                    if t - lastLoud >= 0.1 {
                        let tau = asin(min(abs(Double(value)) / amplitude, 1)) / (2 * Double.pi * 1_000)
                        beeps.append(t - tau)
                    }
                    lastLoud = t
                }
            }
            guard reader.status == .completed else { throw SyncError("audio read did not complete") }
        }
        return Measurement(flashes: flashes, beeps: beeps)
    }

    /// Worst A/V disagreement (flash vs beep of the same event, seconds) and the
    /// worst deviation of either from the source event time.
    public struct Report: Sendable {
        public var events: Int
        public var maxAVError: Double
        public var maxFlashError: Double
        public var maxBeepError: Double
    }

    public static func compare(events: [Double], measurement m: Measurement) throws -> Report {
        guard m.flashes.count == events.count, m.beeps.count == events.count else {
            throw SyncError("expected \(events.count) events, found \(m.flashes.count) flashes and \(m.beeps.count) beeps")
        }
        var av = 0.0, flash = 0.0, beep = 0.0
        for i in events.indices {
            av = max(av, abs(m.flashes[i] - m.beeps[i]))
            flash = max(flash, abs(m.flashes[i] - events[i]))
            beep = max(beep, abs(m.beeps[i] - events[i]))
        }
        return Report(events: events.count, maxAVError: av, maxFlashError: flash, maxBeepError: beep)
    }
}

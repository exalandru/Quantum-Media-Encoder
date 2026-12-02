import Foundation
import AVFoundation
import CoreMedia
import AudioToolbox

/// One source audio track and what the pipeline does with it.
struct AudioTrackPlan {
    let track: AVAssetTrack
    let format: CMFormatDescription
    /// Source track duration (its own time range).
    let duration: CMTime
    let timeRange: CMTimeRange
    let sampleRate: Double
    let channels: Int
    /// nil = compressed passthrough.
    var aac: AACPlan?
    /// AAC only: channel layouts to try, best first. The source's own layout, then
    /// the AAC-native orders of the same speaker set (the encoder refuses e.g.
    /// MPEG 5.1 "L R C LFE Ls Rs" and takes "C L R Ls Rs LFE"; the PCM decode
    /// converts the channel order).
    var layoutCandidates: [Data] = []

    var codec: String { fourccString(CMFormatDescriptionGetMediaSubType(format)) }
}

/// Everything needed to decode a source track and encode it as AAC-LC.
struct AACPlan {
    /// Output rate: the source rate when 44.1/48 kHz, else 48 kHz.
    let sampleRate: Double
    /// The source's rate: the PCM decode stays at it and the encoder input resamples
    /// (an AVAssetReader that resamples drops its converter tail: 25 frames at 32 → 48 kHz, measured).
    var sourceRate: Double = 0
    let channels: Int
    /// Encoder bitrate of this track: `bitratePerPair * channels / 2`.
    let bitrate: Int
    /// The layout the PCM decode and the AAC encoder both use (chosen from the candidates).
    var layout: Data
    var readerSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM,
         AVSampleRateKey: sourceRate > 0 ? sourceRate : sampleRate,
         AVNumberOfChannelsKey: channels,
         AVChannelLayoutKey: layout,
         AVLinearPCMBitDepthKey: 32,
         AVLinearPCMIsFloatKey: true,
         AVLinearPCMIsNonInterleaved: false,
         AVLinearPCMIsBigEndianKey: false]
    }
    var writerSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC,
         AVSampleRateKey: sampleRate,
         AVNumberOfChannelsKey: channels,
         AVChannelLayoutKey: layout,
         AVEncoderBitRateKey: bitrate]
    }
}

enum AudioPlanner {
    static let maxChannels = 8

    /// Source audio tracks for the recipe's audio mode. Every refusal here
    /// happens before any file exists.
    static func plan(asset: AVURLAsset, mode: AudioMode) async throws -> [AudioTrackPlan] {
        if mode == .none { return [] }
        var plans: [AudioTrackPlan] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let (formats, range) = try await track.load(.formatDescriptions, .timeRange)
            guard let format = formats.first else {
                throw PipelineError.unreadableAsset("audio track without format description")
            }
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
            let rate = (asbd?.mSampleRate ?? 0) > 0 ? asbd!.mSampleRate : 48_000
            let channels = Int(asbd?.mChannelsPerFrame ?? 0)
            var aac: AACPlan?
            var candidatesForTrack: [Data] = []
            if case .aac(let bitrate) = mode {
                let codec = fourccString(CMFormatDescriptionGetMediaSubType(format))
                guard channels >= 1 else { throw PipelineError.audioTranscodeUnsupported(format: codec) }
                guard channels <= maxChannels else { throw PipelineError.audioChannelsUnsupported(channels: channels) }
                guard bitrate > 0 else { throw PipelineError.audioBitrateUnsupported(bitrate: bitrate, channels: channels) }
                guard try await track.load(.isDecodable) else { throw PipelineError.audioTranscodeUnsupported(format: codec) }
                let candidates = layoutCandidates(format: format, channels: channels)
                guard let layout = candidates.first else { throw PipelineError.audioTranscodeUnsupported(format: codec) }
                let outRate = (rate == 44_100 || rate == 48_000) ? rate : 48_000
                let trackBitrate = bitrate * channels / 2
                guard let accepted = encoderAccepts(bitrate: trackBitrate, rate: outRate, channels: channels) else {
                    throw PipelineError.audioTranscodeUnsupported(format: codec)
                }
                guard accepted else { throw PipelineError.audioBitrateUnsupported(bitrate: trackBitrate, channels: channels) }
                aac = AACPlan(sampleRate: outRate, sourceRate: rate, channels: channels, bitrate: trackBitrate, layout: layout)
                candidatesForTrack = candidates
            }
            plans.append(AudioTrackPlan(track: track, format: format, duration: range.duration, timeRange: range,
                                        sampleRate: rate, channels: channels, aac: aac,
                                        layoutCandidates: candidatesForTrack))
        }
        return plans
    }

    /// Whether the AAC-LC encoder offers this bitrate for this rate and channel
    /// count (AudioToolbox's own list). Nil when the encoder cannot be queried
    /// for this configuration at all. `AVAssetWriter.canApply` is not enough: it
    /// accepted 500 Mbit/s and then failed at the first append (measured).
    static func encoderAccepts(bitrate: Int, rate: Double, channels: Int) -> Bool? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var size: UInt32 = 0
        let specifier = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_AvailableEncodeBitRates, specifier, &asbd, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioValueRange>.size) else { return nil }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioFormatGetProperty(kAudioFormatProperty_AvailableEncodeBitRates, specifier, &asbd, &size, &ranges) == noErr else {
            return nil
        }
        return ranges.contains { Double(bitrate) >= $0.mMinimum && Double(bitrate) <= $0.mMaximum }
    }

    /// AAC-native layout tags per channel count.
    private static let nativeTags: [Int: [AudioChannelLayoutTag]] = [
        1: [kAudioChannelLayoutTag_Mono], 2: [kAudioChannelLayoutTag_Stereo], 3: [kAudioChannelLayoutTag_AAC_3_0],
        4: [kAudioChannelLayoutTag_Quadraphonic, kAudioChannelLayoutTag_AAC_4_0], 5: [kAudioChannelLayoutTag_AAC_5_0],
        6: [kAudioChannelLayoutTag_AAC_5_1, kAudioChannelLayoutTag_AAC_6_0],
        7: [kAudioChannelLayoutTag_AAC_6_1, kAudioChannelLayoutTag_AAC_7_0],
        8: [kAudioChannelLayoutTag_AAC_7_1, kAudioChannelLayoutTag_AAC_Octagonal],
    ]

    private static func tagLayout(_ tag: AudioChannelLayoutTag) -> Data {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
    }

    /// The speaker labels of a layout (nil when it cannot be expanded).
    static func labels(of layout: Data) -> [AudioChannelLabel]? {
        var data = layout
        return data.withUnsafeMutableBytes { raw -> [AudioChannelLabel]? in
            guard raw.count >= MemoryLayout<AudioChannelLayout>.size - MemoryLayout<AudioChannelDescription>.size else { return nil }
            var resolved: UnsafeMutableRawPointer = raw.baseAddress!
            var owned: UnsafeMutableRawPointer?
            defer { owned?.deallocate() }
            let tag = resolved.assumingMemoryBound(to: AudioChannelLayout.self).pointee.mChannelLayoutTag
            if tag == kAudioChannelLayoutTag_UseChannelBitmap { return nil }
            if tag != kAudioChannelLayoutTag_UseChannelDescriptions {
                var t = tag
                var size: UInt32 = 0
                guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size), &t, &size) == noErr,
                      size > 0 else { return nil }
                let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
                owned = buffer
                guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size), &t, &size, buffer) == noErr else { return nil }
                resolved = buffer
            }
            let header = resolved.assumingMemoryBound(to: AudioChannelLayout.self)
            let n = Int(header.pointee.mNumberChannelDescriptions)
            let descriptions = UnsafeMutableRawPointer(resolved + MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions)!)
                .assumingMemoryBound(to: AudioChannelDescription.self)
            return (0..<n).map { descriptions[$0].mChannelLabel }
        }
    }

    /// Layouts to offer the encoder, best first: the source's own, then the
    /// AAC-native orders of exactly the same speaker set. Empty for >2 channels
    /// without a declared layout (guessing a speaker order would be a silent change).
    static func layoutCandidates(format: CMFormatDescription, channels: Int) -> [Data] {
        var size = 0
        var declared: Data?
        if let pointer = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size),
           size >= MemoryLayout<AudioChannelLayout>.size - MemoryLayout<AudioChannelDescription>.size,
           pointer.pointee.mChannelLayoutTag != 0 {
            declared = Data(bytes: pointer, count: size)
        }
        if declared == nil, channels <= 2 { declared = tagLayout(channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo) }
        guard let declared else { return [] }
        guard let sourceLabels = labels(of: declared) else { return [declared] }
        var result = [declared]
        for tag in nativeTags[channels] ?? [] {
            let native = tagLayout(tag)
            if let nativeLabels = labels(of: native), nativeLabels.sorted() == sourceLabels.sorted(), native != declared {
                result.append(native)
            }
        }
        return result
    }

    /// The writer inputs: passthrough inputs copy the source format, AAC inputs
    /// carry the encoder settings. `canApply` is asked first because an
    /// unacceptable settings dictionary would otherwise be an exception.
    static func makeWriterInputs(plans: inout [AudioTrackPlan], writer: AVAssetWriter, container: OutputContainer) throws -> [AVAssetWriterInput] {
        var inputs: [AVAssetWriterInput] = []
        for index in plans.indices {
            let plan = plans[index]
            let input: AVAssetWriterInput
            if var aac = plan.aac {
                // Layout: the first candidate the encoder takes at all (any bitrate); then the
                // bitrate must be one it takes for that layout — two different refusals.
                var chosen: Data?
                for candidate in plan.layoutCandidates {
                    var probe = aac.writerSettings
                    probe[AVChannelLayoutKey] = candidate
                    probe[AVEncoderBitRateKey] = nil
                    if writer.canApply(outputSettings: probe, forMediaType: .audio) { chosen = candidate; break }
                }
                guard let chosen else { throw PipelineError.audioTranscodeUnsupported(format: plan.codec) }
                aac.layout = chosen
                plans[index].aac = aac
                guard writer.canApply(outputSettings: aac.writerSettings, forMediaType: .audio) else {
                    throw PipelineError.audioBitrateUnsupported(bitrate: aac.bitrate, channels: aac.channels)
                }
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: aac.writerSettings)
                guard writer.canAdd(input) else {
                    throw PipelineError.audioTranscodeUnsupported(format: plan.codec)
                }
            } else {
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: plan.format)
                guard writer.canAdd(input) else {
                    throw PipelineError.audioPassthroughImpossible(format: plan.codec, container: container.rawValue)
                }
            }
            writer.add(input)
            inputs.append(input)
        }
        return inputs
    }

    /// True when the start trim on this track's first copied packet is only AVFoundation's own implicit AAC
    /// priming, not something the file states.
    ///
    /// Measured (a L-SMASH-made MP4 and the same media as fragmented MP4; `probe` in the R1a report): when the
    /// file has no authoritative priming information (no edit list that skips into the media, no `roll` sample
    /// group) the reader still presents the track without its first 2112 samples, by attaching
    /// `TrimDurationAtStart = 2112` to the first buffer and marking it
    /// `IsGradualDecoderRefreshAuthoritative = 0`. `AVAssetWriter` honours that trim when it is copied by
    /// shortening the output's edit list by 2112 samples without starting the edit inside the media, and
    /// AVFoundation then removes the implicit priming once more when it reads the copy: the copy presents
    /// 2 × 2112 samples (44 ms) less than the source. With an authoritative source (iPhone, Apple encoders,
    /// AVAssetWriter files: flag = 1) the writer writes the skip into the edit list and everything matches.
    /// So the trim is dropped from the copy exactly when it is not authoritative: the copy then carries the
    /// same lack of information as the source and is presented identically.
    static func startTrimIsImplicit(_ first: CMSampleBuffer?) -> Bool {
        guard let first,
              CMGetAttachment(first, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil) != nil,
              let flag = CMGetAttachment(first, key: "IsGradualDecoderRefreshAuthoritative" as CFString, attachmentModeOut: nil)
        else { return false }
        return (flag as? NSNumber)?.boolValue == false
    }

    /// One reader for all audio tracks. A trim window is applied as the reader's
    /// time range: the reader clips the first and last packet with the
    /// `TrimDurationAtStart/End` sample attachments, which AVAssetWriter honours
    /// (measured: MOV and MP4 audio length = window within a sample).
    static func makeReader(asset: AVURLAsset, plans: [AudioTrackPlan], window: TimeWindow?) throws
        -> (reader: AVAssetReader, outputs: [AVAssetReaderTrackOutput]) {
        let reader = try AVAssetReader(asset: asset)
        if let window, window.isTrimmed {
            reader.timeRange = CMTimeRange(start: window.start, end: window.end)
        }
        var outputs: [AVAssetReaderTrackOutput] = []
        for plan in plans {
            let output = AVAssetReaderTrackOutput(track: plan.track, outputSettings: plan.aac?.readerSettings)
            guard reader.canAdd(output) else {
                if plan.aac != nil { throw PipelineError.audioTranscodeUnsupported(format: plan.codec) }
                throw PipelineError.readerFailed("cannot add audio output")
            }
            reader.add(output)
            outputs.append(output)
        }
        return (reader, outputs)
    }

    /// Movie timescale that lets every passthrough LPCM track's edit be sample-exact. The writer's
    /// default (600) truncates the edit duration to 1/600 s, which cuts up to 1.7 ms (e.g. 21 of
    /// 130048 samples at 32 kHz) off the end of the audio on playback. The LCM of 600 and the
    /// integer sample rates keeps the common 600 grid; nil = leave the writer's default.
    static func movieTimeScale(for plans: [AudioTrackPlan]) -> Int32? {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        var scale = 600
        var any = false
        for plan in plans where plan.aac == nil {
            guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(plan.format)?.pointee,
                  asbd.mFormatID == kAudioFormatLinearPCM else { continue }
            let rate = Int(plan.sampleRate)
            guard rate > 0, Double(rate) == plan.sampleRate else { return nil }
            scale = scale / gcd(scale, rate) * rate
            guard scale <= 1_000_000 else { return nil }
            any = true
        }
        return any ? Int32(scale) : nil
    }

    /// Frames `track` presents, counted from the undecoded samples the reader delivers (it
    /// applies the edit list: with a 1/600 s movie timescale, 130048 stored samples at 32 kHz
    /// read back as 130027, measured). For LPCM (one frame per packet) this is exact; the
    /// track time range is not.
    static func storedFrameCount(of track: AVAssetTrack, in asset: AVAsset) throws -> Int {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw PipelineError.readerFailed("cannot read the audio samples") }
        reader.add(output)
        guard reader.startReading() else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "cannot read audio samples")
        }
        var frames = 0
        while let buffer = output.copyNextSampleBuffer() { frames += CMSampleBufferGetNumSamples(buffer) }
        guard reader.status == .completed else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "audio read did not complete")
        }
        return frames
    }

    /// Frames a decoded read of `track` delivers, and the rate they are at.
    static func decodedFrameCount(of track: AVAssetTrack, in asset: AVAsset) throws -> (frames: Int, rate: Double) {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        guard reader.canAdd(output) else { throw PipelineError.readerFailed("cannot decode the output audio") }
        reader.add(output)
        guard reader.startReading() else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "cannot read back output audio")
        }
        var frames = 0
        var rate = 0.0
        while let buffer = output.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(buffer)
            if n > 0, rate == 0, let fd = CMSampleBufferGetFormatDescription(buffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
                rate = asbd.mSampleRate
            }
            frames += n
        }
        guard reader.status == .completed else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "output audio read-back did not complete")
        }
        return (frames, rate)
    }
}

import Foundation
import Dispatch
import AVFoundation
import CoreMedia
import CoreVideo

/// Everything the engine knows about a source before it can be converted.
/// Every field is measured, never assumed; unknown fields are nil, not guessed.
public struct ProbeReport: Codable, Sendable {
    public var url: String
    public var container: String
    public var supported: Bool
    /// Duration of the VIDEO track's content (leading empty edits excluded),
    /// not `asset.duration` (which includes audio and offsets).
    public var duration: Double
    /// Presentation time of the first video content, source timeline.
    public var videoStart: Double
    public var videoCodec: String
    public var videoCodecName: String
    public var width: Int
    public var height: Int
    public var fps: Double?
    public var isVFR: Bool
    public var frameCount: Int?
    public var primaries: String?
    public var transfer: String?
    public var matrix: String?
    /// "video" (limited) or "full"; an absent flag means video range.
    public var range: String
    public var audioFormat: String?
    public var audioChannels: Int?
    public var audioSampleRate: Double?
    public var audioBitrate: Int?
    public var warnings: [String]
    /// Fields that rule 3 would assume (BT.709) with an empty recipe: source
    /// tag missing AND video height >= 720. Computed, never stored by callers.
    public var assumedColorFields: [String]
    /// Chroma location of the source: the declared `kCVImageBufferChromaLocation_*`
    /// value, or "Left" (the 4:2:0 / 4:2:2 industry default, never Center) when
    /// nothing is declared, or "None" for 4:4:4 (no siting).
    public var chromaLocation: String
    /// True when `chromaLocation` is the default above, not read from the file.
    public var chromaLocationAssumed: Bool

    public init(url: String, container: String, supported: Bool, duration: Double, videoStart: Double,
                videoCodec: String, videoCodecName: String, width: Int, height: Int,
                fps: Double?, isVFR: Bool, frameCount: Int?,
                primaries: String?, transfer: String?, matrix: String?, range: String,
                audioFormat: String?, audioChannels: Int?, audioSampleRate: Double?, audioBitrate: Int?,
                warnings: [String], assumedColorFields: [String] = [],
                chromaLocation: String = "Left", chromaLocationAssumed: Bool = true) {
        self.url = url
        self.container = container
        self.supported = supported
        self.duration = duration
        self.videoStart = videoStart
        self.videoCodec = videoCodec
        self.videoCodecName = videoCodecName
        self.width = width
        self.height = height
        self.fps = fps
        self.isVFR = isVFR
        self.frameCount = frameCount
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
        self.audioFormat = audioFormat
        self.audioChannels = audioChannels
        self.audioSampleRate = audioSampleRate
        self.audioBitrate = audioBitrate
        self.warnings = warnings
        self.assumedColorFields = assumedColorFields
        self.chromaLocation = chromaLocation
        self.chromaLocationAssumed = chromaLocationAssumed
    }
}

public enum ProbeError: Error, Equatable {
    case unreadableAsset(String)
    /// Refused on the file extension, before the file is opened.
    case unsupportedContainer(String)
    case noVideoTrack
}


/// Dedicated queue for blocking probe reads (AVAssetReader sample-buffer
/// pulls and sample-cursor walks). Concurrent + userInitiated so a burst of
/// probes cannot pin Swift's cooperative thread pool.
private let probeBlockingQueue = DispatchQueue(label: "com.qme.probe.blocking", qos: .userInitiated, attributes: .concurrent)

/// Executes `body` on `probeBlockingQueue` and resumes via a continuation.
private func runBlocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        probeBlockingQueue.async {
            do {
                continuation.resume(returning: try body())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// AVAsset/AVAssetTrack are not Sendable, but here they are only read inside
/// the single closure passed to `runBlocking` (never concurrently, never
/// after the closure returns), so boxing them is safe.
private struct ProbeInputs: @unchecked Sendable {
    let asset: AVURLAsset
    let track: AVAssetTrack
}

/// Start of the first non-empty edit segment of a track = where its content
/// begins on the source timeline. A leading empty edit (a start offset) is not
/// content. Tracks without segments start at the track's own start.
func contentStart(of track: AVAssetTrack) async throws -> CMTime {
    let segments = try await track.load(.segments)
    if let first = segments.first(where: { !$0.isEmpty }) {
        return first.timeMapping.target.start
    }
    return try await track.load(.timeRange).start
}

/// Sample-duration scan over the first N samples: equal durations = CFR,
/// anything else = VFR. Honest and cheap (never scans the whole file).
private func isVFR(asset: AVURLAsset, track: AVAssetTrack) throws -> Bool {
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    let reader = try AVAssetReader(asset: asset)
    reader.add(output)
    guard reader.startReading() else {
        throw ProbeError.unreadableAsset("reader failed to start: \(reader.error?.localizedDescription ?? "unknown")")
    }
    var durations: Set<Double> = []
    var scanned = 0
    while scanned < 32 {
        guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
        // Marker-only buffers carry no media — not frames.
        if CMSampleBufferGetNumSamples(sampleBuffer) == 0 { continue }
        durations.insert(CMTimeGetSeconds(CMSampleBufferGetDuration(sampleBuffer)))
        scanned += 1
    }
    reader.cancelReading()
    return durations.count > 1
}

/// Exact video sample count without decoding or reading media data: the
/// sample cursor walks the track's samples in PRESENTATION order, and a
/// sample is counted when its presentation interval [pts, pts+duration)
/// overlaps the source (media) time range of at least one non-empty edit
/// segment — exactly the samples AVAssetReader presents. Half-open
/// comparison (exact CMTime, no Double seconds): `pts < segEnd &&
/// pts+duration > segStart`. A track without segments counts every sample.
func videoSampleCount(of track: AVAssetTrack, segments: [AVAssetTrackSegment]) -> Int? {
    guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else { return nil }
    let sourceRanges = segments.filter { !$0.isEmpty }.map { $0.timeMapping.source }
    var count = 0
    while true {
        let pts = cursor.presentationTimeStamp
        guard pts.isValid else { break }
        if segments.isEmpty {
            count += 1
        } else {
            let dur = cursor.currentSampleDuration
            let end = (dur.isValid && dur != .indefinite) ? CMTimeAdd(pts, dur) : pts
            if sourceRanges.contains(where: { range in
                CMTimeCompare(pts, range.end) < 0
                    && CMTimeCompare(end, range.start) > 0
            }) {
                count += 1
            }
        }
        let stepped = cursor.stepInPresentationOrder(byCount: 1)
        if stepped <= 0 { break }
    }
    return count
}

private func codecName(_ fourcc: String) -> String {
    switch fourcc {
    case "avc1", "avc3": return "H.264"
    case "hvc1", "hev1", "dvh1": return "HEVC"
    case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x": return "ProRes"
    case "jpeg": return "JPEG"
    case "mjpeg", "jmfg": return "MJPEG"
    default: return fourcc
    }
}

public enum Probe {
    public static func probe(_ url: URL) async throws -> ProbeReport {
        let asset = AVURLAsset(url: url)
        let container = url.pathExtension.lowercased()
        guard OutputContainer.from(container) != nil else {
            throw ProbeError.unsupportedContainer(container)
        }

        let vtracks: [AVAssetTrack]
        do {
            vtracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw ProbeError.unreadableAsset(error.localizedDescription)
        }
        guard let vtrack = vtracks.first else { throw ProbeError.noVideoTrack }

        let (formats, naturalSize, nominalFPS, trackRange) = try await vtrack.load(
            .formatDescriptions, .naturalSize, .nominalFrameRate, .timeRange)
        guard let format = formats.first else {
            throw ProbeError.unreadableAsset("no format description")
        }
        let videoCodec = fourccString(CMFormatDescriptionGetMediaSubType(format))
        let start = try await contentStart(of: vtrack)
        let duration = (trackRange.end - start).seconds
        let fps = nominalFPS > 0 ? Double(nominalFPS) : nil
        let inputs = ProbeInputs(asset: asset, track: vtrack)
        let segments = try await vtrack.load(.segments)
        let vfr = try await runBlocking { try isVFR(asset: inputs.asset, track: inputs.track) }
        let frameCount = try await runBlocking { videoSampleCount(of: inputs.track, segments: segments) }
        let tags = VideoColorFacts(format)
        let height = Int(naturalSize.height)
        var assumedFields: [String] = []
        if height >= 720 {
            if tags.primaries == nil { assumedFields.append("primaries") }
            if tags.transfer == nil { assumedFields.append("transfer") }
            if tags.matrix == nil { assumedFields.append("matrix") }
        }

        let location = ChromaLocationFacts(format).resolved
        let is444 = EncodedVideoFacts(format).chroma == "444"
        let chromaLocation = is444 ? "None" : location.name
        let chromaLocationAssumed = is444 ? false : location.assumed

        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        var audioFormat: String? = nil
        var audioChannels: Int? = nil
        var audioSampleRate: Double? = nil
        var audioBitrate: Int? = nil
        if let audioTrack {
            let (audioFormats, rate) = try await audioTrack.load(.formatDescriptions, .estimatedDataRate)
            audioBitrate = Int(rate)
            if let desc = audioFormats.first {
                audioFormat = fourccString(CMFormatDescriptionGetMediaSubType(desc))
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                    audioChannels = Int(asbd.pointee.mChannelsPerFrame)
                    audioSampleRate = Double(asbd.pointee.mSampleRate)
                }
            }
        }

        var warnings: [String] = []
        if fps == nil { warnings.append("nominal frame rate unavailable") }

        // V1 refuses HDR rather than silently washing it out (decision 2026-11-28).
        if tags.isHDR {
            warnings.append("HDR source (PQ/HLG/BT.2020) — refused in V1 (simple conversion only)")
        }
        let supported = !tags.isHDR

        return ProbeReport(
            url: url.path,
            container: container,
            supported: supported,
            duration: duration,
            videoStart: start.seconds,
            videoCodec: videoCodec,
            videoCodecName: codecName(videoCodec),
            width: Int(naturalSize.width),
            height: Int(naturalSize.height),
            fps: fps,
            isVFR: vfr,
            frameCount: frameCount,
            primaries: tags.primaries,
            transfer: tags.transfer,
            matrix: tags.matrix,
            range: tags.range,
            audioFormat: audioFormat,
            audioChannels: audioChannels,
            audioSampleRate: audioSampleRate,
            audioBitrate: audioBitrate,
            warnings: warnings,
            assumedColorFields: assumedFields,
            chromaLocation: chromaLocation,
            chromaLocationAssumed: chromaLocationAssumed
        )
    }
}

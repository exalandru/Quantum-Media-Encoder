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
    /// Fields the engine assumes with an empty recipe: the source tag is missing (any height). The values
    /// are `assumedColorValues` (BT.709 from 720 lines up, BT.601 below). Computed, never stored by callers.
    public var assumedColorFields: [String]
    /// Chroma location of the source: the declared `kCVImageBufferChromaLocation_*`
    /// value, or "Left" (the 4:2:0 / 4:2:2 industry default, never Center) when
    /// nothing is declared, or "None" for 4:4:4 (no siting).
    public var chromaLocation: String
    /// True when `chromaLocation` is the default above, not read from the file.
    public var chromaLocationAssumed: Bool
    /// The video track's format description says it carries an alpha channel (`ContainsAlphaChannel`).
    public var hasAlpha: Bool
    /// Sample bit depth and chroma format of the source stream ("420" / "422" / "444"), read from its codec
    /// configuration record. Nil when the record does not say (ProRes states no depth) or in older stored reports.
    public var bitDepth: Int?
    public var chromaFormat: String?
    /// PQ or HLG when the source transfer function is an HDR one; nil otherwise.
    public var hdrTransfer: HDRTransfer?
    /// BT.2020 primaries or matrix without an HDR transfer (wide-gamut SDR). Nil only in older stored reports.
    public var wideGamutSDR: Bool?
    /// Mastering display colour volume (ST 2086, 24 bytes) and content light level (CTA-861.3, 4 bytes) exactly
    /// as the file stores them; nil when the file carries none.
    public var masteringDisplayColorVolume: Data?
    public var contentLightLevel: Data?
    /// The Dolby Vision configuration record the file declares, if any.
    public var dolbyVision: DolbyVisionConfig?

    /// The assumed fields with the values the output will carry ("primaries" → "ITU_R_709_2", …).
    public var assumedColorValues: [String: String] {
        let rule = AssumedColor.rule(height: height)
        return Dictionary(uniqueKeysWithValues: assumedColorFields.compactMap { field in
            rule.value(for: field).map { (field, $0) }
        })
    }

    /// "BT.709" or "BT.601": what the UI shows in "assumed BT.601". Nil when nothing is assumed.
    public var assumedColorLabel: String? {
        assumedColorFields.isEmpty ? nil : AssumedColor.rule(height: height).label
    }

    public init(url: String, container: String, supported: Bool, duration: Double, videoStart: Double,
                videoCodec: String, videoCodecName: String, width: Int, height: Int,
                fps: Double?, isVFR: Bool, frameCount: Int?,
                primaries: String?, transfer: String?, matrix: String?, range: String,
                audioFormat: String?, audioChannels: Int?, audioSampleRate: Double?, audioBitrate: Int?,
                warnings: [String], assumedColorFields: [String] = [],
                chromaLocation: String = "Left", chromaLocationAssumed: Bool = true, hasAlpha: Bool = false,
                bitDepth: Int? = nil, chromaFormat: String? = nil, hdrTransfer: HDRTransfer? = nil,
                wideGamutSDR: Bool? = nil, masteringDisplayColorVolume: Data? = nil,
                contentLightLevel: Data? = nil, dolbyVision: DolbyVisionConfig? = nil) {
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
        self.hasAlpha = hasAlpha
        self.bitDepth = bitDepth
        self.chromaFormat = chromaFormat
        self.hdrTransfer = hdrTransfer
        self.wideGamutSDR = wideGamutSDR
        self.masteringDisplayColorVolume = masteringDisplayColorVolume
        self.contentLightLevel = contentLightLevel
        self.dolbyVision = dolbyVision
    }
}

/// The colour the engine assumes for a source that does not declare it (per missing field only; a declared
/// field is never changed). By height of the stored frame:
/// - 720 lines and up: BT.709 primaries / transfer / matrix;
/// - below 720: BT.601 matrix, the BT.709 transfer function (601 and 709 share it), primaries EBU 3213 for
///   576 lines (PAL), SMPTE C otherwise.
public struct AssumedColor: Sendable, Equatable {
    public let label: String
    public let primaries: String
    public let transfer: String
    public let matrix: String

    public static func rule(height: Int) -> AssumedColor {
        if height >= 720 {
            return AssumedColor(label: "BT.709", primaries: kCVImageBufferColorPrimaries_ITU_R_709_2 as String,
                                transfer: kCVImageBufferTransferFunction_ITU_R_709_2 as String,
                                matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
        }
        return AssumedColor(label: "BT.601",
                            primaries: (height == 576 ? kCVImageBufferColorPrimaries_EBU_3213 : kCVImageBufferColorPrimaries_SMPTE_C) as String,
                            transfer: kCVImageBufferTransferFunction_ITU_R_709_2 as String,
                            matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
    }

    public func value(for field: String) -> String? {
        switch field {
        case "primaries": return primaries
        case "transfer": return transfer
        case "matrix": return matrix
        default: return nil
        }
    }
}

public enum ProbeError: Error, Equatable {
    case unreadableAsset(String)
    /// Refused on the file extension, before the file is opened.
    case unsupportedContainer(String)
    case noVideoTrack
}

extension ProbeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unreadableAsset(let m): return "macOS cannot read this file: \(m)"
        case .unsupportedContainer(let ext): return "“.\(ext)” files are not supported (mov and mp4 only)"
        case .noVideoTrack: return "The file has no video track"
        }
    }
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

/// AVAssetTrack is not Sendable, but here it is only read inside the single
/// closure passed to `runBlocking` (never concurrently, never after the
/// closure returns), so boxing it is safe.
private struct ProbeInputs: @unchecked Sendable {
    let track: AVAssetTrack
}

private struct TrackBox: @unchecked Sendable {
    let tracks: [AVAssetTrack]
}

/// Bytes the sample tables promise beyond the end of the file (0 when the file is complete). A truncated
/// download keeps its index (moov first) and opens fine, but its last samples do not exist: reading it would
/// fail halfway through a conversion. The last sample of each track in decode order is the furthest one.
private func missingBytes(tracks: [AVAssetTrack], fileURL: URL) -> Int64 {
    guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return 0 }
    var missing: Int64 = 0
    for track in tracks {
        guard let cursor = track.makeSampleCursorAtLastSampleInDecodeOrder() else { continue }
        if let storage = cursor.currentChunkStorageURL, !isSameFile(storage, fileURL) { continue }
        let range = cursor.currentSampleStorageRange
        missing = max(missing, range.offset + range.length - Int64(size))
    }
    return missing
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

/// Result of the presentation-order sample-cursor walk: the exact count of
/// presented frames and whether the source is VFR.
struct PresentedSamples {
    /// Exact count of presented samples (see `presentedSamples` for the rule).
    var frameCount: Int
    /// True when the PTS deltas between consecutive PRESENTED samples are not
    /// all equal (exact CMTime compare, not Double seconds). The last presented
    /// sample has no successor, so it is ignored for this decision — it only
    /// contributes to the count. With 0–1 presented samples the deltas are
    /// vacuously equal, so isVFR is false.
    var isVFR: Bool
}

/// One presentation-order sample-cursor walk over the whole presented timeline,
/// counted AND classified in a single pass. The cursor walks the track's
/// samples in PRESENTATION order, and a sample is presented when its
/// presentation interval [pts, pts+duration) overlaps the source (media) time
/// range of at least one non-empty edit segment — exactly the samples
/// AVAssetReader presents. Half-open comparison (exact CMTime, no Double
/// seconds): `pts < segEnd && pts+duration > segStart`. A track without
/// segments presents every sample. Returns nil only when the track has no
/// sample cursor.
func presentedSamples(of track: AVAssetTrack, segments: [AVAssetTrackSegment]) -> PresentedSamples? {
    guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else { return nil }
    let sourceRanges = segments.filter { !$0.isEmpty }.map { $0.timeMapping.source }
    var count = 0
    var deltas: [CMTime] = []
    var prevPTS: CMTime? = nil
    while true {
        let pts = cursor.presentationTimeStamp
        guard pts.isValid else { break }
        let dur = cursor.currentSampleDuration
        let end = (dur.isValid && dur != .indefinite) ? CMTimeAdd(pts, dur) : pts
        let presented: Bool
        if segments.isEmpty {
            presented = true
        } else {
            presented = sourceRanges.contains(where: { range in
                CMTimeCompare(pts, range.end) < 0
                    && CMTimeCompare(end, range.start) > 0
            })
        }
        if presented {
            count += 1
            if let prev = prevPTS { deltas.append(CMTimeSubtract(pts, prev)) }
            prevPTS = pts
        }
        let stepped = cursor.stepInPresentationOrder(byCount: 1)
        if stepped <= 0 { break }
    }
    let allEqual = deltas.allSatisfy { CMTimeCompare($0, deltas[0]) == 0 }
    return PresentedSamples(frameCount: count, isVFR: !allEqual)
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
        let inputs = ProbeInputs(track: vtrack)
        let segments = try await vtrack.load(.segments)
        let presented = try await runBlocking { presentedSamples(of: inputs.track, segments: segments) }
        let vfr = presented?.isVFR ?? false
        let frameCount = presented?.frameCount
        let tags = VideoColorFacts(format)
        var assumedFields: [String] = []
        if tags.primaries == nil { assumedFields.append("primaries") }
        if tags.transfer == nil { assumedFields.append("transfer") }
        if tags.matrix == nil { assumedFields.append("matrix") }

        let location = ChromaLocationFacts(format).resolved
        let encoded = EncodedVideoFacts(format)
        let hdrMetadata = HDRMetadataFacts(format)
        let is444 = encoded.chroma == "444"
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

        let truncation = try await runBlocking { [boxed = TrackBox(tracks: [vtrack] + (audioTrack.map { [$0] } ?? []))] in
            missingBytes(tracks: boxed.tracks, fileURL: url)
        }
        if truncation > 0 {
            throw ProbeError.unreadableAsset("the file is incomplete: its index points \(Readable.bytes(truncation)) beyond the end of the file (a truncated copy or an interrupted download)")
        }

        var warnings: [String] = []
        if fps == nil { warnings.append("nominal frame rate unavailable") }

        // PQ / HLG sources are readable: whether a recipe may convert them is `HDRPolicy`'s decision. Wide-gamut SDR
        // (BT.2020 without an HDR transfer) is refused outright: nothing converts it.
        if tags.isWideGamutSDR {
            warnings.append("SDR source tagged BT.2020 (wide gamut without an HDR transfer) — not supported in this version")
        }
        let supported = !tags.isWideGamutSDR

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
            chromaLocationAssumed: chromaLocationAssumed,
            hasAlpha: (CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? NSNumber)?.boolValue ?? false,
            bitDepth: encoded.bitDepth,
            chromaFormat: encoded.chroma,
            hdrTransfer: tags.hdrTransfer,
            wideGamutSDR: tags.isWideGamutSDR,
            masteringDisplayColorVolume: hdrMetadata.masteringDisplay,
            contentLightLevel: hdrMetadata.contentLight,
            dolbyVision: hdrMetadata.dolbyVision
        )
    }
}

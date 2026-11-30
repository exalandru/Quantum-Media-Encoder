import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

/// Every refusal and every failed verification is one of these. A throw means
/// no output file exists at the destination and no `.part` is left behind.
public enum PipelineError: Error, Equatable {
    case unreadableAsset(String)
    case unsupportedSource(String)
    /// Destination is (or aliases, via symlink/hard link, or collides with the
    /// `.part` name of) the source file.
    case destinationIsSource(String)
    /// Destination exists and the call did not request overwrite.
    case destinationExists(String)
    case containerCodecUnsupported(codec: String, container: String)
    case pixelFormatUnsupported(codec: String, candidates: [String])
    case conformUnsupported(Double)
    /// After per-field resolution (recipe value, else source value) some of
    /// primaries/transfer/matrix are still unknown (untagged source, silent
    /// recipe). Refused: AVFoundation would invent tags for them.
    case colorTagsIncomplete(missing: [String])
    case colorRangeConflict(requested: String, produced: String)
    case audioPassthroughImpossible(format: String, container: String)
    case readerFailed(String)
    case writeFailed(String)
    case outputFormatMismatch(String)
    case sourceFrameCountMismatch(source: Int, appended: Int)
    case frameCountMismatch(appended: Int, written: Int)
    case durationMismatch(source: Double, written: Double)
    case audioMismatch(String)
    case colorTagsMismatch(field: String, expected: String?, actual: String?)
    case colorTagsUnreadable
    case cancelled
    /// Crop / output size outside what the chain can produce (named reason).
    case invalidGeometry(String)
    /// The source declares this color field and the recipe asks for a different
    /// value. V1 has no gamut/transfer conversion, and a bare retag of a known
    /// source would ship wrong colours.
    case colorConversionUnsupported(field: String)
    /// Metal / texture-cache interop could not run the chain.
    case filterChainUnavailable(String)
    /// The source declares a chroma location the chain cannot resample from
    /// (supported: Left, Center, TopLeft).
    case unsupportedChromaLocation(String)
    // --- E3: trims ---
    /// Trim start is negative or a time is not finite.
    case trimInvalid(String)
    /// Trim duration is zero or negative.
    case trimDurationInvalid(Double)
    /// Trim start is at or after the end of the source video.
    case trimStartBeyondSource(start: Double, sourceDuration: Double)
    /// The trim range contains no presented video frame.
    case trimYieldsNoFrames
    /// The written audio is not the trim length within one audio sample: this
    /// audio format cannot be cut sample-accurately without re-encoding. Choose
    /// the AAC transcode explicitly; there is no silent fallback.
    case audioTrimRequiresTranscode(format: String)
    // --- E3: conform (the unsupported rate reuses `conformUnsupported`) ---
    /// The written frames are not at the exact k/fps instants (verification failed).
    case conformMismatch(String)
    // --- E3: AAC transcode ---
    case audioChannelsUnsupported(channels: Int)
    case audioBitrateUnsupported(bitrate: Int, channels: Int)
    /// The reader cannot decode this source audio to PCM, or the AAC encoder
    /// does not accept its layout.
    case audioTranscodeUnsupported(format: String)
    // --- E3: video remux ---
    /// `copyVideo` together with an option that would change the video.
    case remuxOptionConflict(String)
    /// `copyVideo` with an AAC transcode: a remux never re-encodes anything.
    case remuxAudioTranscodeUnsupported
    /// A copied sample differs from the source's (verification failed).
    case remuxDataMismatch(String)
}

extension PipelineError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unreadableAsset(let m): return "Unreadable source: \(m)"
        case .unsupportedSource(let m): return "Unsupported source: \(m)"
        case .destinationIsSource(let p): return "Refusing to write over the source file: \(p)"
        case .destinationExists(let p): return "Destination already exists: \(p)"
        case .containerCodecUnsupported(let c, let k): return "\(c) cannot be written into \(k)"
        case .pixelFormatUnsupported(let c, let l): return "No supported encoder pixel format for \(c) (tried \(l.joined(separator: ", ")))"
        case .conformUnsupported(let f): return "Frame-rate conform to \(f) fps is not supported (23.976, 24, 25, 29.97, 30, 50, 59.94, 60 only)"
        case .colorTagsIncomplete(let m): return "The source does not declare its color \(m.joined(separator: ", ")), and the recipe does not either. Declare them explicitly in the recipe (e.g. BT.709: primaries, transfer and matrix) so the output is tagged on purpose, not guessed."
        case .colorRangeConflict(let r, let p): return "Requested \(r) range, but the encoder format produces \(p) range"
        case .audioPassthroughImpossible(let f, let k): return "Audio (\(f)) cannot be passed through into \(k); choose to drop audio explicitly"
        case .readerFailed(let m): return "Reading the source failed: \(m)"
        case .writeFailed(let m): return "Writing failed: \(m)"
        case .outputFormatMismatch(let m): return "Output format mismatch: \(m)"
        case .sourceFrameCountMismatch(let s, let a): return "Source has \(s) frames but \(a) were read"
        case .frameCountMismatch(let a, let w): return "Frame count mismatch: appended \(a), output has \(w)"
        case .durationMismatch(let s, let w): return "Duration mismatch: source \(s) s, output \(w) s"
        case .audioMismatch(let m): return "Audio mismatch: \(m)"
        case .colorTagsMismatch(let f, let e, let a): return "Color tag \(f) mismatch: expected \(e ?? "none"), output has \(a ?? "none")"
        case .colorTagsUnreadable: return "Output color tags could not be read"
        case .cancelled: return "Cancelled"
        case .invalidGeometry(let m): return "Invalid crop/size: \(m)"
        case .colorConversionUnsupported(let f): return "The source declares its color \(f) and the recipe asks for a different one. Converting \(f) is not supported (only the matrix is converted); a bare retag would ship wrong colours."
        case .filterChainUnavailable(let m): return "The Metal filter chain cannot run: \(m)"
        case .unsupportedChromaLocation(let l): return "The source declares chroma location \(l); resampling chroma from it is not supported (Left, Center and TopLeft only)."
        case .trimInvalid(let m): return "Invalid trim: \(m)"
        case .trimDurationInvalid(let d): return "Invalid trim: the duration (\(d) s) must be greater than zero"
        case .trimStartBeyondSource(let s, let d): return "Invalid trim: it starts at \(s) s, but the source video is only \(d) s long"
        case .trimYieldsNoFrames: return "Invalid trim: the range contains no video frame"
        case .audioTrimRequiresTranscode(let f): return "Audio (\(f)) cannot be cut sample-accurately without re-encoding; choose the AAC transcode explicitly"
        case .conformMismatch(let m): return "Conform verification failed: \(m)"
        case .audioChannelsUnsupported(let c): return "AAC transcode supports up to 8 audio channels; the source has \(c)"
        case .audioBitrateUnsupported(let b, let c): return "The AAC encoder does not accept \(b) bit/s for \(c) channel(s)"
        case .audioTranscodeUnsupported(let f): return "Audio (\(f)) cannot be transcoded to AAC: the source is not decodable or its channel layout is not encodable"
        case .remuxOptionConflict(let o): return "Video copy cannot be combined with \(o): that would require re-encoding"
        case .remuxAudioTranscodeUnsupported: return "Video copy cannot be combined with an AAC transcode: a copy never re-encodes anything; choose audio copy or none, or a real video codec"
        case .remuxDataMismatch(let m): return "Copied video differs from the source: \(m)"
        }
    }
}

public struct ConvertResult: Sendable {
    public var outputURL: URL
    public var framesWritten: Int
    public var sourceDuration: Double
    public var writtenDuration: Double
    public var pixelFormat: OSType
    /// True only if at least one audio track was actually copied into the output
    /// (compressed, untouched). False for an AAC transcode: see `audioTranscoded`.
    public var audioPassedThrough: Bool
    /// Fields actually assumed (BT.709) for this conversion: source tag missing
    /// and height >= 720, with no recipe value for the field.
    public var assumedColorFields: [String]
    /// Conform only: output frames that repeat the previous source frame, and
    /// source frames of the window that no output instant selected.
    public var conformDuplicated: Int = 0
    public var conformDropped: Int = 0
    /// True when every audio track was decoded and re-encoded as AAC.
    public var audioTranscoded: Bool = false
    /// True when the compressed video was copied (remux), not re-encoded.
    public var videoCopied: Bool = false
    /// Things the conversion did not carry over (named, never silent).
    public var warnings: [String] = []
}

/// Test seams (internal). Production callers never set these.
struct PipelineHooks: Sendable {
    /// Called on the video lane before each video sample is appended.
    var onVideoSample: (@Sendable (Int) throws -> Void)?
    /// Called after the writer finished, before verification and publication.
    var afterFinish: (@Sendable () throws -> Void)?
    /// Added to the decoded frame count of a trimmed audio track during verification
    /// (proves the "not sample-accurate" refusal fires; no format measured so far needs it).
    var audioFrameSkew = 0
}

/// The `.part` file keeps the real container extension so AVFoundation can
/// read it back; the rename at the end makes the file atomic-ish.
func partURL(for destination: URL) -> URL {
    let name = destination.deletingPathExtension().lastPathComponent
    let ext = destination.pathExtension
    let dir = destination.deletingLastPathComponent()
    return dir.appendingPathComponent("\(name).part.\(ext)")
}

/// True when two file URLs name the same file: same standardized,
/// symlink-resolved path, or (when both exist) the same file identity, which
/// also catches hard links and case-insensitive aliases.
func isSameFile(_ a: URL, _ b: URL) -> Bool {
    let ra = a.standardizedFileURL.resolvingSymlinksInPath()
    let rb = b.standardizedFileURL.resolvingSymlinksInPath()
    if ra.path == rb.path { return true }
    let fm = FileManager.default
    guard fm.fileExists(atPath: ra.path), fm.fileExists(atPath: rb.path),
          let ia = try? ra.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
          let ib = try? rb.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    else { return false }
    return ia.isEqual(ib)
}

public enum Pipeline {
    /// Probe a source off the caller's actor.
    @concurrent
    public static func probe(_ url: URL) async throws -> ProbeReport {
        try await Probe.probe(url)
    }

    /// Convert one file. Runs off the main actor, honours Task cancellation,
    /// and reports progress as a fraction (0…1) of the source VIDEO duration.
    ///
    /// - Never writes over `url`; never replaces an existing `destination`
    ///   unless `overwrite` is true.
    /// - On any throw (including cancellation) no file is left at
    ///   `destination` (an existing file is untouched) and no `.part` remains.
    ///
    /// Timeline rule: the source timeline is the authority. The output
    /// session starts at the earliest first-sample time across the copied
    /// tracks, so relative A/V offsets are preserved while a leading empty
    /// offset (e.g. video starting at 1.5 s) is not re-created as a gap.
    @concurrent
    public static func convert(url: URL, recipe: Recipe, destination: URL, overwrite: Bool = false,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> ConvertResult {
        try await run(url: url, recipe: recipe, destination: destination, overwrite: overwrite,
                      progress: progress, hooks: nil)
    }

    static func run(url: URL, recipe: Recipe, destination: URL, overwrite: Bool,
                    progress: (@Sendable (Double) -> Void)?, hooks: PipelineHooks?) async throws -> ConvertResult {
        let job = Job()
        return try await withTaskCancellationHandler {
            try await execute(url: url, recipe: recipe, destination: destination, overwrite: overwrite,
                              progress: progress, hooks: hooks, job: job)
        } onCancel: {
            job.cancel()
        }
    }

    private static func firstSample(_ output: AVAssetReaderOutput, accept: ((CMSampleBuffer) -> Bool)? = nil) -> CMSampleBuffer? {
        while let buffer = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(buffer) > 0, accept?(buffer) ?? true { return buffer }
        }
        return nil
    }

    /// Same samples, new times (compressed data and image buffers are shared, not copied).
    static func retime(_ sample: CMSampleBuffer, pts: CMTime, duration: CMTime) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                                                    sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                    sampleBufferOut: &out) == noErr, let out else {
            throw PipelineError.writeFailed("cannot retime a video sample")
        }
        return out
    }

    /// Everything resolved before a writer exists (all refusals live here).
    private struct Prepared {
        let url: URL
        let recipe: Recipe
        let destination: URL
        let overwrite: Bool
        let progress: (@Sendable (Double) -> Void)?
        let hooks: PipelineHooks?
        let job: Job
        let report: ProbeReport
        let asset: AVURLAsset
        let vtrack: AVAssetTrack
        let sourceFormat: CMFormatDescription
        let preferredTransform: CGAffineTransform
        let trackRange: CMTimeRange
        let videoStart: CMTime
        let window: TimeWindow
        /// Presented source frames inside the window (only loaded when a trim,
        /// a conform or a remux needs them).
        let windowFrames: [SourceFrame]
        let allFrames: [SourceFrame]
        let conform: ConformRate?
        var audioPlans: [AudioTrackPlan]
        let warnings: [String]
    }

    /// The video reader's range. Under a trim it starts at the first presented
    /// frame of the window, not at the window start: a frame that straddles the
    /// start would otherwise be delivered with its PTS clamped to the range start
    /// (measured on IMG_0784: an extra frame at exactly the trim start).
    private static func videoReaderRange(_ p: Prepared) -> CMTimeRange {
        if p.window.isTrimmed, let first = p.windowFrames.first {
            return CMTimeRange(start: first.pts, end: p.window.end)
        }
        return CMTimeRange(start: p.videoStart, end: p.trackRange.end)
    }

    /// `copyVideo` together with anything that would change the video is refused.
    private static func checkRemuxRecipe(_ recipe: Recipe) throws {
        if case .aac = recipe.audio { throw PipelineError.remuxAudioTranscodeUnsupported }
        if recipe.colorTags.hasAny { throw PipelineError.remuxOptionConflict("colour tags") }
        if let crop = recipe.crop, !crop.isZero { throw PipelineError.remuxOptionConflict("a crop") }
        if recipe.size != nil { throw PipelineError.remuxOptionConflict("an output size") }
        if recipe.conformFPS != nil { throw PipelineError.remuxOptionConflict("a frame-rate conform") }
    }

    private static func execute(url: URL, recipe: Recipe, destination: URL, overwrite: Bool,
                                progress: (@Sendable (Double) -> Void)?, hooks: PipelineHooks?,
                                job: Job) async throws -> ConvertResult {
        let fm = FileManager.default
        let part = partURL(for: destination)

        // --- Refusals that never touch the disk ---
        if isSameFile(url, destination) { throw PipelineError.destinationIsSource(destination.path) }
        if isSameFile(url, part) { throw PipelineError.destinationIsSource(part.path) }
        if !overwrite && fm.fileExists(atPath: destination.path) {
            throw PipelineError.destinationExists(destination.path)
        }
        var conform: ConformRate?
        if let fps = recipe.conformFPS {
            guard let rate = ConformRate(fps: fps) else { throw PipelineError.conformUnsupported(fps) }
            conform = rate
        }
        if recipe.copyVideo {
            try checkRemuxRecipe(recipe)
        } else {
            guard recipe.codec.isAllowed(in: recipe.container) else {
                throw PipelineError.containerCodecUnsupported(codec: recipe.codec.rawValue,
                                                              container: recipe.container.rawValue)
            }
        }
        if Task.isCancelled { throw PipelineError.cancelled }

        let report: ProbeReport
        do {
            report = try await Probe.probe(url)
        } catch ProbeError.unsupportedContainer(let ext) {
            throw PipelineError.unsupportedSource("source container \"\(ext)\" is not supported (mov/mp4 only)")
        }
        guard report.supported else {
            throw PipelineError.unsupportedSource(report.warnings.joined(separator: "; "))
        }

        let asset = AVURLAsset(url: url)
        guard let vtrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw PipelineError.unreadableAsset("no video track")
        }
        let (formats, preferredTransform, trackRange) = try await vtrack.load(
            .formatDescriptions, .preferredTransform, .timeRange)
        guard let sourceFormat = formats.first else {
            throw PipelineError.unreadableAsset("no format description")
        }
        let videoStart = try await contentStart(of: vtrack)

        // --- E3: the window and the presented frames inside it ---
        let window = try TimeWindow.resolve(trim: recipe.trim, videoStart: videoStart, contentEnd: trackRange.end)
        var allFrames: [SourceFrame] = []
        var windowFrames: [SourceFrame] = []
        if window.isTrimmed || conform != nil || recipe.copyVideo {
            let segments = try await vtrack.load(.segments)
            let track = UncheckedBox(vtrack)
            allFrames = try SourceFrames.load(track: track.value, segments: segments)
            windowFrames = allFrames.filter { window.contains($0.pts) }
            if windowFrames.isEmpty {
                if window.isTrimmed { throw PipelineError.trimYieldsNoFrames }
                throw PipelineError.unreadableAsset("no video frames")
            }
        }
        // Audio: refusals (channels, bitrate, decodability) before any file.
        let audioPlans = try await AudioPlanner.plan(asset: asset, mode: recipe.audio)

        // Tracks the engine does not carry over are named, never dropped silently.
        var warnings: [String] = []
        let dropped = try await asset.load(.tracks).filter { $0.mediaType != .video && $0.mediaType != .audio }
        if !dropped.isEmpty {
            let kinds = Set(dropped.map { $0.mediaType.rawValue }).sorted().joined(separator: ", ")
            warnings.append("\(dropped.count) non-audio/video track(s) not carried over (\(kinds)); timecode and metadata tracks are dropped")
        }

        let prepared = Prepared(
            url: url, recipe: recipe, destination: destination, overwrite: overwrite, progress: progress,
            hooks: hooks, job: job, report: report, asset: asset, vtrack: vtrack, sourceFormat: sourceFormat,
            preferredTransform: preferredTransform, trackRange: trackRange, videoStart: videoStart, window: window,
            windowFrames: windowFrames, allFrames: allFrames, conform: conform, audioPlans: audioPlans,
            warnings: warnings)
        if recipe.copyVideo { return try await executeRemux(prepared) }
        return try await executeEncode(prepared)
    }

    private struct UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ value: T) { self.value = value } }

    /// Starts the readers and returns the first accepted video sample and the
    /// first sample of every audio output.
    private static func startReaders(_ readers: [AVAssetReader], videoOutput: AVAssetReaderOutput,
                                     audioOutputs: [AVAssetReaderOutput],
                                     accept: ((CMSampleBuffer) -> Bool)?) throws
        -> (video: CMSampleBuffer, audio: [CMSampleBuffer?]) {
        for reader in readers {
            guard reader.startReading() else {
                throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "reader failed to start")
            }
        }
        guard let firstVideo = firstSample(videoOutput, accept: accept) else {
            throw PipelineError.readerFailed(readers.first?.error?.localizedDescription ?? "no video samples")
        }
        return (firstVideo, audioOutputs.map { firstSample($0) })
    }

    private static func executeEncode(_ prepared: Prepared) async throws -> ConvertResult {
        var p = prepared
        let recipe = p.recipe, report = p.report, job = p.job, window = p.window
        let fm = FileManager.default
        let part = partURL(for: p.destination)

        let candidate = try await PixelFormatCapability.measure(codec: recipe.codec)
        if let requested = recipe.colorTags.range, requested != candidate.range {
            throw PipelineError.colorRangeConflict(requested: requested, produced: candidate.range)
        }
        let sourceFormat = p.sourceFormat

        // --- Color tags: per field, recipe wins, else the source's own ---
        let sourceTags = VideoColorFacts(sourceFormat)
        let expected0 = (
            primaries: recipe.colorTags.primaries ?? sourceTags.primaries,
            transfer: recipe.colorTags.transfer ?? sourceTags.transfer,
            matrix: recipe.colorTags.matrix ?? sourceTags.matrix
        )
        // Rule 3: only for height >= 720 — the BT.709 constant, recorded as assumed.
        var expected = expected0
        var assumed: [String] = []
        if report.height >= 720 {
            if expected.primaries == nil {
                expected.primaries = kCVImageBufferColorPrimaries_ITU_R_709_2 as String
                assumed.append("primaries")
            }
            if expected.transfer == nil {
                expected.transfer = kCVImageBufferTransferFunction_ITU_R_709_2 as String
                assumed.append("transfer")
            }
            if expected.matrix == nil {
                expected.matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
                assumed.append("matrix")
            }
        }
        var missing: [String] = []
        if expected.primaries == nil { missing.append("primaries") }
        if expected.transfer == nil { missing.append("transfer") }
        if expected.matrix == nil { missing.append("matrix") }
        // Fail closed. The writer can only tag all three or none, and AVFoundation
        // invents default tags (measured: SMPTE_C for an untagged SD-sized source)
        // when none are given, so an unresolved field would silently drift.
        // Only height < 720 stays refused under an empty recipe (rule 4).
        guard missing.isEmpty else {
            throw PipelineError.colorTagsIncomplete(missing: missing)
        }

        // --- E2: color conversion rules and geometry (all before any file exists) ---
        // No gamut/transfer conversion in V1: retagging a field the source declares
        // would ship wrong colours. Declaring an untagged field stays a declaration.
        if let wanted = recipe.colorTags.primaries, let have = sourceTags.primaries, wanted != have {
            throw PipelineError.colorConversionUnsupported(field: "primaries")
        }
        if let wanted = recipe.colorTags.transfer, let have = sourceTags.transfer, wanted != have {
            throw PipelineError.colorConversionUnsupported(field: "transfer")
        }
        // The matrix IS converted when the source declares one and the output differs.
        let matrixConversion = sourceTags.matrix != nil && sourceTags.matrix != expected.matrix
        let wantsGeometry = recipe.crop != nil || recipe.size != nil
        var chain: FilterChain?
        var geometry: ChainGeometry?
        // Chroma siting of the source (declared, else Left) and of every produced buffer.
        let sourceLocation = ChromaLocationFacts(sourceFormat)
        let subsampled = candidate.chroma != "444"
        var outputChromaLocation: String?
        if wantsGeometry || matrixConversion {
            let resolved = try ChainGeometry.resolve(
                sourceWidth: Int(sourceFormat.videoDimensions.width), sourceHeight: Int(sourceFormat.videoDimensions.height),
                crop: recipe.crop, size: recipe.size, fit: recipe.fit, chroma: candidate.chroma)
            let geometryChanges = !resolved.isIdentityGeometry
            if geometryChanges || matrixConversion {
                // Identity bypass is decided above; from here the Metal chain runs.
                guard let dst = ColorMath.matrix(tag: expected.matrix),
                      let src = ColorMath.matrix(tag: sourceTags.matrix ?? expected.matrix) else {
                    throw PipelineError.colorConversionUnsupported(field: "matrix")
                }
                // Typed refusal before any file exists (the bypass path never resamples chroma).
                var sourceSiting = ColorMath.Siting.left
                if let declared = sourceLocation.declared {
                    guard let parsed = ColorMath.Siting(cvName: declared) else {
                        throw PipelineError.unsupportedChromaLocation(declared)
                    }
                    sourceSiting = parsed
                }
                chain = try FilterChain(geometry: resolved, sourceFormat: candidate.osType,
                                        destinationFormat: candidate.osType, sourceMatrix: src, destinationMatrix: dst,
                                        sourceSiting: sourceSiting, destinationSiting: ColorMath.outputSiting)
                geometry = resolved
                if subsampled { outputChromaLocation = ColorMath.outputSiting.cvName }
            }
        }

        try? fm.removeItem(at: part) // stale part of an earlier run; ours by name

        var succeeded = false
        defer {
            if !succeeded {
                job.tearDown() // cancels reader(s) and, if started, the writer
                try? fm.removeItem(at: part)
            }
        }

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: part, fileType: recipe.container.fileType)
        } catch {
            throw PipelineError.writeFailed(error.localizedDescription)
        }

        let dimensions = sourceFormat.videoDimensions
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: recipe.codec.fourcc,
            AVVideoWidthKey: geometry?.outW ?? Int(dimensions.width),
            AVVideoHeightKey: geometry?.outH ?? Int(dimensions.height),
        ]
        if let p = expected.primaries, let t = expected.transfer, let m = expected.matrix {
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: p,
                AVVideoTransferFunctionKey: t,
                AVVideoYCbCrMatrixKey: m,
            ]
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.transform = p.preferredTransform
        if let conform = p.conform { videoInput.mediaTimeScale = conform.mediaTimeScale }
        guard writer.canAdd(videoInput) else {
            throw PipelineError.containerCodecUnsupported(codec: recipe.codec.rawValue,
                                                          container: recipe.container.rawValue)
        }
        writer.add(videoInput)
        var stage: ChainStage?
        if let chain, let geometry, let p = expected.primaries, let t = expected.transfer, let m = expected.matrix {
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: candidate.osType,
                    kCVPixelBufferWidthKey as String: geometry.outW,
                    kCVPixelBufferHeightKey as String: geometry.outH,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ])
            stage = ChainStage(chain: chain, adaptor: adaptor, tags: (p, t, m), chromaLocation: outputChromaLocation)
        }

        // Audio inputs: passthrough is decided by the writer, AAC by its encoder settings.
        let audioInputs = try AudioPlanner.makeWriterInputs(plans: &p.audioPlans, writer: writer, container: recipe.container)

        // --- Readers: video decoded to the measured pixel format; audio compressed (or decoded for AAC) ---
        let videoReader = try AVAssetReader(asset: p.asset)
        // Start at the first real content, so an empty leading edit does not
        // make the decoder synthesize a frame at t = 0. A trim starts at the window.
        videoReader.timeRange = videoReaderRange(p)
        var readerSettings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: candidate.osType]
        if stage != nil {
            // The chain wraps the decoded planes as Metal textures: zero-copy needs IOSurface backing.
            readerSettings[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
            readerSettings[kCVPixelBufferMetalCompatibilityKey as String] = true
        }
        let videoOutput = AVAssetReaderTrackOutput(track: p.vtrack, outputSettings: readerSettings)
        guard videoReader.canAdd(videoOutput) else { throw PipelineError.readerFailed("cannot add video output") }
        videoReader.add(videoOutput)

        var readers = [videoReader]
        var audioOutputs: [AVAssetReaderTrackOutput] = []
        if !p.audioPlans.isEmpty {
            let audio = try AudioPlanner.makeReader(asset: p.asset, plans: p.audioPlans, window: window)
            readers.append(audio.reader)
            audioOutputs = audio.outputs
        }
        job.attach(writer: writer, readers: readers)

        let windowCopy = window
        let accept: (@Sendable (CMSampleBuffer) -> Bool)? = window.isTrimmed
            ? { @Sendable sample in windowCopy.contains(CMSampleBufferGetPresentationTimeStamp(sample)) }
            : nil
        let started = try startReaders(readers, videoOutput: videoOutput, audioOutputs: audioOutputs, accept: accept)
        let firstVideo = started.video
        let audioFirst = started.audio

        // Session start. A trim starts the output at the window start (every
        // sample's output time = its source time − window start, audio packets
        // that straddle it are clipped by the reader's trim attachments).
        // Otherwise the earliest first sample, so a leading offset is not re-created as a gap.
        var sessionStart = CMSampleBufferGetPresentationTimeStamp(firstVideo)
        if window.isTrimmed {
            sessionStart = window.start
        } else {
            for case let buffer? in audioFirst {
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                if CMTimeCompare(pts, sessionStart) < 0 { sessionStart = pts }
            }
        }

        guard writer.startWriting() else {
            throw PipelineError.writeFailed(writer.error?.localizedDescription ?? "writer failed to start")
        }
        writer.startSession(atSourceTime: sessionStart)
        job.markStarted()

        // --- Copy: one serial queue per input, joined by a DispatchGroup ---
        let gate = ProgressGate(p.progress)
        let total = (window.end - window.start).seconds
        let startSeconds = window.start.seconds
        let mapper: (@Sendable (CMSampleBuffer) throws -> CMSampleBuffer)? = stage.map { activeStage in
            { @Sendable sample in try activeStage.map(sample) }
        }
        let hooks = p.hooks
        var sampler: ConformSamplerBox?
        var expand: (@Sendable (CMSampleBuffer) throws -> [CMSampleBuffer])?
        var flush: (@Sendable () throws -> [CMSampleBuffer])?
        if let rate = p.conform {
            let box = ConformSamplerBox(ConformSampler(rate: rate, origin: window.start, windowLength: window.length))
            sampler = box
            let frameDuration = rate.frameDuration
            expand = { @Sendable sample in
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let mapped = try mapper?(sample) ?? sample
                return try box.push(mapped, pts: pts).map { try retime($0.0, pts: box.outputTime($0.1), duration: frameDuration) }
            }
            flush = { @Sendable in
                try box.flush().map { try retime($0.0, pts: box.outputTime($0.1), duration: frameDuration) }
            }
        }
        let videoLane = Lane(name: "video", output: videoOutput, input: videoInput, writer: writer,
                             first: firstVideo, accept: accept, onSample: { sample, index in
            try hooks?.onVideoSample?(index)
            if total > 0 {
                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                gate.report((pts - startSeconds) / total)
            }
        }, mapSample: sampler == nil ? mapper : nil, expand: expand, flush: flush)
        var lanes = [videoLane]
        for (i, input) in audioInputs.enumerated() {
            lanes.append(Lane(name: "audio\(i)", output: audioOutputs[i], input: input, writer: writer,
                              first: audioFirst[i]))
        }

        let group = DispatchGroup()
        for lane in lanes { lane.start(job: job, group: group) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { continuation.resume() }
        }

        if job.userCancelled || Task.isCancelled { throw PipelineError.cancelled }
        if let error = job.error { throw error }
        for reader in readers where reader.status == .failed {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "unknown reader failure")
        }
        for reader in readers where reader.status != .completed {
            throw PipelineError.readerFailed("reader ended in status \(reader.status.rawValue)")
        }

        // Frames read must be exactly the presented frames of the window.
        let framesRead = videoLane.readCount
        let framesAppended = videoLane.count
        let expectedRead = (window.isTrimmed || p.conform != nil) ? p.windowFrames.count : report.frameCount
        if let expectedRead, expectedRead != framesRead {
            throw PipelineError.sourceFrameCountMismatch(source: expectedRead, appended: framesRead)
        }
        var expectedWritten = framesRead
        var duplicated = 0, dropped = 0
        if let box = sampler {
            let s = box.sampler
            expectedWritten = s.total
            duplicated = s.duplicated
            dropped = s.dropped
            guard framesAppended == s.total else {
                throw PipelineError.conformMismatch("appended \(framesAppended) frames, expected \(s.total)")
            }
        }

        // Session end: the window / source video track's own end (the authority).
        // Decoded sample buffers carry no reliable duration, so `last PTS + duration`
        // would cut the final reordered frame (the 90 → 89 H.264 failure). Audio
        // lanes contribute their real packet end if it reaches further — except
        // under a trim, where the reader already clipped the audio to the window.
        var sessionEnd = CMTimeCompare(window.end, videoLane.maxEnd) > 0 ? window.end : videoLane.maxEnd
        if window.isTrimmed, sampler == nil, let last = p.windowFrames.map({ exactSum($0.pts, $0.duration) }).max(by: { CMTimeCompare($0, $1) < 0 }),
           CMTimeCompare(last, sessionEnd) > 0 {
            sessionEnd = last
        }
        if !window.isTrimmed {
            for lane in lanes.dropFirst() where lane.maxEnd.isValid && CMTimeCompare(lane.maxEnd, sessionEnd) > 0 {
                sessionEnd = lane.maxEnd
            }
        }
        writer.endSession(atSourceTime: sessionEnd)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw PipelineError.writeFailed(writer.error?.localizedDescription ?? "writer ended in status \(writer.status.rawValue)")
        }
        try hooks?.afterFinish?()
        if Task.isCancelled { throw PipelineError.cancelled }

        // --- Verify from disk ---
        let verified = try await verify(part: part, p: p, candidate: candidate, expected: expected,
                                        expectedFrames: expectedWritten,
                                        expectedSize: geometry.map { ($0.outW, $0.outH) })

        try publish(part: part, destination: p.destination, overwrite: p.overwrite)
        succeeded = true
        gate.report(1, force: true)

        return ConvertResult(
            outputURL: p.destination,
            framesWritten: framesAppended,
            sourceDuration: report.duration,
            writtenDuration: verified,
            pixelFormat: candidate.osType,
            audioPassedThrough: !audioInputs.isEmpty && !p.audioPlans.contains { $0.aac != nil },
            assumedColorFields: assumed,
            conformDuplicated: duplicated,
            conformDropped: dropped,
            audioTranscoded: p.audioPlans.contains { $0.aac != nil },
            videoCopied: false,
            warnings: p.warnings
        )
    }

    /// Never replace silently, never leave a half file.
    private static func publish(part: URL, destination: URL, overwrite: Bool) throws {
        let fm = FileManager.default
        if Task.isCancelled { throw PipelineError.cancelled }
        do {
            if fm.fileExists(atPath: destination.path) {
                guard overwrite else { throw PipelineError.destinationExists(destination.path) }
                _ = try fm.replaceItemAt(destination, withItemAt: part)
            } else {
                try fm.moveItem(at: part, to: destination)
            }
        } catch let error as PipelineError {
            throw error
        } catch {
            throw PipelineError.writeFailed(error.localizedDescription)
        }
    }

    /// Lane-queue-confined conform state (the lane's serial queue is the only toucher).
    final class ConformSamplerBox: @unchecked Sendable {
        private(set) var sampler: ConformSampler
        init(_ sampler: ConformSampler) { self.sampler = sampler }
        func push(_ frame: CMSampleBuffer, pts: CMTime) -> [(CMSampleBuffer, Int)] { sampler.push(frame, pts: pts) }
        func flush() -> [(CMSampleBuffer, Int)] { sampler.flush() }
        func outputTime(_ k: Int) -> CMTime { sampler.outputTime(k) }
    }

    /// Output PTS of the video track in decode order as the reader hands them out.
    private static func readVideoPTS(_ track: AVAssetTrack, in asset: AVAsset) throws -> [CMTime] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "cannot read back output")
        }
        var pts: [CMTime] = []
        while let buffer = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(buffer) > 0 { pts.append(CMSampleBufferGetPresentationTimeStamp(buffer)) }
        }
        guard reader.status == .completed else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "output read-back did not complete")
        }
        return pts
    }

    /// Re-reads the finished part file. Returns the verified video duration.
    private static func verify(part: URL, p: Prepared, candidate: PixelFormatCandidate,
                               expected: (primaries: String?, transfer: String?, matrix: String?),
                               expectedFrames: Int,
                               expectedSize: (width: Int, height: Int)?) async throws -> Double {
        let recipe = p.recipe, report = p.report
        let output = AVURLAsset(url: part)
        guard let track = try await output.loadTracks(withMediaType: .video).first else {
            throw PipelineError.writeFailed("output has no video track")
        }
        let (formats, range) = try await track.load(.formatDescriptions, .timeRange)
        guard let format = formats.first else { throw PipelineError.colorTagsUnreadable }

        // Codec + stream pixel format.
        let facts = EncodedVideoFacts(format)
        guard facts.codec == recipe.codec.fourcc else {
            throw PipelineError.outputFormatMismatch("codec \(facts.codec), expected \(recipe.codec.fourcc)")
        }
        guard facts.chroma == candidate.chroma else {
            throw PipelineError.outputFormatMismatch("chroma \(facts.chroma ?? "unknown"), expected \(candidate.chroma)")
        }
        if recipe.codec == .h264 || recipe.codec == .hevc, facts.bitDepth != candidate.bitDepth {
            throw PipelineError.outputFormatMismatch(
                "bit depth \(facts.bitDepth.map(String.init) ?? "unknown"), expected \(candidate.bitDepth ?? 0)")
        }

        if let expectedSize {
            let d = format.videoDimensions
            guard Int(d.width) == expectedSize.width, Int(d.height) == expectedSize.height else {
                throw PipelineError.outputFormatMismatch(
                    "size \(d.width)x\(d.height), expected \(expectedSize.width)x\(expectedSize.height)")
            }
        }

        // Frame count: what a reader actually delivers.
        let written = try readVideoPTS(track, in: output).sorted { CMTimeCompare($0, $1) < 0 }
        guard written.count == expectedFrames else {
            throw PipelineError.frameCountMismatch(appended: expectedFrames, written: written.count)
        }
        // Conform: every written frame sits at exactly k/fps from the first.
        if let rate = p.conform, let first = written.first {
            for (k, pts) in written.enumerated() {
                guard CMTimeCompare(exactDifference(pts, first), rate.instant(k)) == 0 else {
                    throw PipelineError.conformMismatch(
                        "frame \(k) is at \(exactDifference(pts, first).seconds) s, expected \(rate.instant(k).seconds) s")
                }
            }
        }

        // Duration: video content vs video content. The output track's timeRange
        // includes a leading empty edit (a preserved A/V offset), which is not
        // content; the source side (Probe) excludes it the same way.
        let writtenStart = try await contentStart(of: track)
        let writtenDuration = (range.end - writtenStart).seconds
        let expectedDuration = p.window.length.seconds
        let outFPS = p.conform?.fps ?? report.fps ?? 24
        let tolerance = max(1.5 / outFPS, 0.05)
        guard abs(writtenDuration - expectedDuration) <= tolerance else {
            throw PipelineError.durationMismatch(source: expectedDuration, written: writtenDuration)
        }

        // Color tags: fail closed — compared field by field, nil included.
        let actual = VideoColorFacts(format)
        let checks: [(String, String?, String?)] = [
            ("primaries", expected.primaries, actual.primaries),
            ("transfer", expected.transfer, actual.transfer),
            ("matrix", expected.matrix, actual.matrix),
        ]
        for (field, want, got) in checks where want != got {
            throw PipelineError.colorTagsMismatch(field: field, expected: want, actual: got)
        }
        guard actual.range == candidate.range else {
            throw PipelineError.colorTagsMismatch(field: "range", expected: candidate.range, actual: actual.range)
        }

        try await verifyAudio(output: output, p: p)
        return writtenDuration
    }

    /// Audio: every source track present, the right codec, the right length.
    private static func verifyAudio(output: AVURLAsset, p: Prepared) async throws {
        let outAudio = try await output.loadTracks(withMediaType: .audio)
        guard outAudio.count == p.audioPlans.count else {
            throw PipelineError.audioMismatch("output has \(outAudio.count) audio tracks, expected \(p.audioPlans.count)")
        }
        for (plan, outTrack) in zip(p.audioPlans, outAudio) {
            let (outFormats, outRange) = try await outTrack.load(.formatDescriptions, .timeRange)
            guard let outFormat = outFormats.first else { throw PipelineError.audioMismatch("audio track without format") }
            let outSubtype = CMFormatDescriptionGetMediaSubType(outFormat)
            let wantSubtype = plan.aac != nil ? kAudioFormatMPEG4AAC : CMFormatDescriptionGetMediaSubType(plan.format)
            guard outSubtype == wantSubtype else {
                throw PipelineError.audioMismatch("audio codec \(fourccString(outSubtype)), expected \(fourccString(wantSubtype))")
            }
            if let aac = plan.aac {
                let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(outFormat)?.pointee
                guard Int(asbd?.mChannelsPerFrame ?? 0) == aac.channels, asbd?.mSampleRate == aac.sampleRate else {
                    throw PipelineError.audioMismatch("AAC output is \(asbd?.mChannelsPerFrame ?? 0) ch at \(asbd?.mSampleRate ?? 0) Hz, expected \(aac.channels) ch at \(aac.sampleRate) Hz")
                }
            }
            if p.window.isTrimmed {
                // The audible overlap of the window with this track, counted in
                // decoded frames (track time ranges are only 1/600 s precise).
                let start = CMTimeCompare(plan.timeRange.start, p.window.start) > 0 ? plan.timeRange.start : p.window.start
                let end = CMTimeCompare(plan.timeRange.end, p.window.end) < 0 ? plan.timeRange.end : p.window.end
                let expectedSeconds = max(exactDifference(end, start).seconds, 0)
                let decoded = try AudioPlanner.decodedFrameCount(of: outTrack, in: output)
                let rate = decoded.rate > 0 ? decoded.rate : plan.sampleRate
                let expectedFrames = expectedSeconds * rate
                guard abs(Double(decoded.frames + (p.hooks?.audioFrameSkew ?? 0)) - expectedFrames) <= 1 else {
                    if plan.aac == nil { throw PipelineError.audioTrimRequiresTranscode(format: plan.codec) }
                    throw PipelineError.audioMismatch(
                        "trimmed AAC has \(decoded.frames) frames, expected \(expectedFrames) (±1)")
                }
            } else {
                let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(plan.format)?.pointee
                let packet = Double(max(asbd?.mFramesPerPacket ?? 1, 1)) / plan.sampleRate
                let delta = abs(outRange.duration.seconds - plan.duration.seconds)
                guard delta <= max(packet, plan.aac != nil ? 2048 / plan.sampleRate : 0) else {
                    throw PipelineError.audioMismatch(
                        "duration \(outRange.duration.seconds) s vs source \(plan.duration.seconds) s (allowed \(packet) s)")
                }
            }
        }
    }

    // MARK: - Video remux (AVAssetExportSession passthrough)

    /// The export session is only touched from one task plus `cancelExport`, which is thread-safe.
    private final class ExportBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ session: AVAssetExportSession) { self.session = session }
    }

    private static func sampleBytes(_ sample: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        return status == kCMBlockBufferNoErr ? data : nil
    }

    /// Runs the export into `part`, reporting progress.
    private static func runExport(_ box: ExportBox, to part: URL, as type: AVFileType, gate: ProgressGate) async throws {
        if #available(macOS 15, *) {
            let session = box.session
            let watcher = Task { [box] in
                for await state in box.session.states(updateInterval: 0.05) {
                    if case .exporting(let progress) = state { gate.report(progress.fractionCompleted) }
                }
            }
            defer { watcher.cancel() }
            try await session.export(to: part, as: type)
        } else {
            let session = box.session
            session.outputURL = part
            session.outputFileType = type
            let watcher = Task { [box] in
                while !Task.isCancelled {
                    gate.report(Double(box.session.progress))
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }
            defer { watcher.cancel() }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { continuation.resume() }
            }
            if session.status != .completed { throw session.error ?? PipelineError.writeFailed("export ended in status \(session.status.rawValue)") }
        }
    }

    /// Video copy = `AVAssetExportPresetPassthrough`. The session copies the compressed samples and writes an
    /// edit list, so a trim at any start is frame-exact (the GOP lead-in stays in the file, hidden by the edit)
    /// and samples past the source's edit end stay hidden too. Audio per mode: passthrough rides along; none
    /// exports a composition of the video (and timecode) tracks only.
    private static func executeRemux(_ p: Prepared) async throws -> ConvertResult {
        let recipe = p.recipe, report = p.report, job = p.job, window = p.window
        let fm = FileManager.default
        let part = partURL(for: p.destination)
        let sourceCodec = fourccString(CMFormatDescriptionGetMediaSubType(p.sourceFormat))
        // ProRes is QuickTime-only; the export session would fail late and opaquely.
        if recipe.container == .mp4, ["apch", "apcn", "apcs", "apco", "ap4h", "ap4x"].contains(sourceCodec) {
            throw PipelineError.containerCodecUnsupported(codec: sourceCodec, container: recipe.container.rawValue)
        }

        var exportAsset: AVAsset = p.asset
        if recipe.audio == .none {
            let composition = AVMutableComposition()
            let video = UncheckedBox(p.vtrack)
            var sources = [video.value]
            sources += try await p.asset.loadTracks(withMediaType: .timecode)
            for track in sources {
                let range = try await track.load(.timeRange)
                guard let target = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw PipelineError.writeFailed("cannot build the video-only composition")
                }
                try target.insertTimeRange(range, of: track, at: range.start)
                if track.mediaType == .video { target.preferredTransform = p.preferredTransform }
            }
            exportAsset = composition
        }
        guard let session = AVAssetExportSession(asset: exportAsset, presetName: AVAssetExportPresetPassthrough) else {
            throw PipelineError.containerCodecUnsupported(codec: sourceCodec, container: recipe.container.rawValue)
        }
        if window.isTrimmed { session.timeRange = CMTimeRange(start: window.start, end: window.end) }
        let box = ExportBox(session)

        try? fm.removeItem(at: part)
        var succeeded = false
        defer {
            if !succeeded {
                job.tearDown()
                try? fm.removeItem(at: part)
            }
        }
        let gate = ProgressGate(p.progress)
        job.markStarted()
        job.onStop { box.session.cancelExport() }
        do {
            try await runExport(box, to: part, as: recipe.container.fileType, gate: gate)
        } catch {
            if job.userCancelled || Task.isCancelled { throw PipelineError.cancelled }
            throw PipelineError.writeFailed(error.localizedDescription)
        }
        if job.userCancelled || Task.isCancelled { throw PipelineError.cancelled }
        try p.hooks?.afterFinish?()

        let verified = try await verifyRemux(part: part, p: p, sourceCodec: sourceCodec)
        try publish(part: part, destination: p.destination, overwrite: p.overwrite)
        succeeded = true
        gate.report(1, force: true)

        // What survived of the tracks the copy does not own (timecode, metadata): named.
        var warnings: [String] = []
        let outTracks = try await AVURLAsset(url: p.destination).load(.tracks)
        let outKinds = outTracks.map { $0.mediaType.rawValue }
        let sourceOther = try await p.asset.load(.tracks).filter { $0.mediaType != .video && $0.mediaType != .audio }
        for kind in Set(sourceOther.map { $0.mediaType.rawValue }).sorted() {
            let before = sourceOther.filter { $0.mediaType.rawValue == kind }.count
            let after = outKinds.filter { $0 == kind }.count
            warnings.append("\(kind) track(s): \(after) of \(before) survived the copy")
        }
        return ConvertResult(
            outputURL: p.destination, framesWritten: verified.frames, sourceDuration: report.duration,
            writtenDuration: verified.duration, pixelFormat: 0,
            audioPassedThrough: !p.audioPlans.isEmpty, assumedColorFields: [], audioTranscoded: false,
            videoCopied: true, warnings: warnings)
    }

    /// Every copied compressed sample is a source sample, byte for byte, in the source's order.
    /// Returns how many samples the output holds (hidden GOP lead-in included).
    private static func verifyPacketsIdentical(source: AVAssetTrack, sourceAsset: AVAsset,
                                               output: AVAssetTrack, outputAsset: AVAsset) throws -> Int {
        func reader(_ track: AVAssetTrack, _ asset: AVAsset) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
            let r = try AVAssetReader(asset: asset)
            let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            r.add(o)
            guard r.startReading() else { throw PipelineError.readerFailed(r.error?.localizedDescription ?? "cannot read back") }
            return (r, o)
        }
        func next(_ o: AVAssetReaderTrackOutput) -> CMSampleBuffer? {
            while let b = o.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(b) > 0 { return b } }
            return nil
        }
        let (outReader, outOutput) = try reader(output, outputAsset)
        let (srcReader, srcOutput) = try reader(source, sourceAsset)
        defer { srcReader.cancelReading(); outReader.cancelReading() }
        guard let firstOut = next(outOutput), let firstBytes = sampleBytes(firstOut) else {
            throw PipelineError.remuxDataMismatch("the copy has no video samples")
        }
        var aligned = false
        while let s = next(srcOutput) {
            if sampleBytes(s) == firstBytes { aligned = true; break }
        }
        guard aligned else { throw PipelineError.remuxDataMismatch("the first copied sample is not in the source") }
        // The rest follow in order. The export drops the open-GOP leading pictures of a cut that starts on
        // a sync sample (they reference the GOP before it and cannot be decoded), so the copy is an ordered
        // subsequence of the source's samples; the presented frame count (checked by the caller) proves that
        // nothing visible was skipped.
        var count = 1
        while let o = next(outOutput) {
            guard let ob = sampleBytes(o) else { throw PipelineError.remuxDataMismatch("copied sample \(count) is unreadable") }
            var found = false
            while let s = next(srcOutput) {
                if sampleBytes(s) == ob { found = true; break }
            }
            guard found else { throw PipelineError.remuxDataMismatch("copied sample \(count) is not in the source (or out of order)") }
            count += 1
        }
        guard outReader.status == .completed else { throw PipelineError.readerFailed(outReader.error?.localizedDescription ?? "output read-back did not complete") }
        return count
    }

    /// Remux verification: codec fourcc, colour description, size, presented frame count (the probe's rule),
    /// byte-identical samples, duration, audio.
    private static func verifyRemux(part: URL, p: Prepared, sourceCodec: String) async throws -> (frames: Int, duration: Double) {
        let output = AVURLAsset(url: part)
        guard let track = try await output.loadTracks(withMediaType: .video).first else {
            throw PipelineError.writeFailed("output has no video track")
        }
        let formats = try await track.load(.formatDescriptions)
        guard let format = formats.first else { throw PipelineError.colorTagsUnreadable }
        let outCodec = fourccString(CMFormatDescriptionGetMediaSubType(format))
        guard outCodec == sourceCodec else {
            throw PipelineError.outputFormatMismatch("codec \(outCodec), expected \(sourceCodec) (copy)")
        }
        let want = VideoColorFacts(p.sourceFormat), got = VideoColorFacts(format)
        for (field, a, b) in [("primaries", want.primaries, got.primaries), ("transfer", want.transfer, got.transfer),
                              ("matrix", want.matrix, got.matrix), ("range", want.range, got.range)] where a != b {
            throw PipelineError.colorTagsMismatch(field: field, expected: a, actual: b)
        }
        let d = format.videoDimensions, sd = p.sourceFormat.videoDimensions
        guard d.width == sd.width, d.height == sd.height else {
            throw PipelineError.outputFormatMismatch("size \(d.width)x\(d.height), expected \(sd.width)x\(sd.height)")
        }

        let probed = try await Probe.probe(part)
        let expectedFrames = p.window.isTrimmed ? p.windowFrames.count : (p.report.frameCount ?? p.windowFrames.count)
        guard probed.frameCount == expectedFrames else {
            throw PipelineError.frameCountMismatch(appended: expectedFrames, written: probed.frameCount ?? -1)
        }
        let expectedDuration = p.window.length.seconds
        guard abs(probed.duration - expectedDuration) <= 1 / max(p.report.fps ?? 24, 1) else {
            throw PipelineError.durationMismatch(source: expectedDuration, written: probed.duration)
        }
        let source = UncheckedBox(p.vtrack), out = UncheckedBox(track)
        _ = try verifyPacketsIdentical(source: source.value, sourceAsset: p.asset, output: out.value, outputAsset: output)
        try await verifyAudio(output: output, p: p)
        return (expectedFrames, probed.duration)
    }
}

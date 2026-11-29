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
        case .conformUnsupported(let f): return "Frame-rate conform (\(f) fps) is not implemented"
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
        }
    }
}

public struct ConvertResult: Sendable {
    public var outputURL: URL
    public var framesWritten: Int
    public var sourceDuration: Double
    public var writtenDuration: Double
    public var pixelFormat: OSType
    /// True only if at least one audio track was actually copied into the output.
    public var audioPassedThrough: Bool
    /// Fields actually assumed (BT.709) for this conversion: source tag missing
    /// and height >= 720, with no recipe value for the field.
    public var assumedColorFields: [String]
}

/// Test seams (internal). Production callers never set these.
struct PipelineHooks: Sendable {
    /// Called on the video lane before each video sample is appended.
    var onVideoSample: (@Sendable (Int) throws -> Void)?
    /// Called after the writer finished, before verification and publication.
    var afterFinish: (@Sendable () throws -> Void)?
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

    private static func firstSample(_ output: AVAssetReaderOutput) -> CMSampleBuffer? {
        while let buffer = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(buffer) > 0 { return buffer }
        }
        return nil
    }

    private struct AudioSource {
        let track: AVAssetTrack
        let format: CMFormatDescription
        let duration: CMTime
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
        if let fps = recipe.conformFPS { throw PipelineError.conformUnsupported(fps) }
        guard recipe.codec.isAllowed(in: recipe.container) else {
            throw PipelineError.containerCodecUnsupported(codec: recipe.codec.rawValue,
                                                          container: recipe.container.rawValue)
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
        let candidate = try await PixelFormatCapability.measure(codec: recipe.codec)
        if let requested = recipe.colorTags.range, requested != candidate.range {
            throw PipelineError.colorRangeConflict(requested: requested, produced: candidate.range)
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

        // --- Audio sources, decided by the writer below ---
        var audioSources: [AudioSource] = []
        if recipe.audio == .passthrough {
            for track in try await asset.loadTracks(withMediaType: .audio) {
                let (audioFormats, range) = try await track.load(.formatDescriptions, .timeRange)
                guard let format = audioFormats.first else {
                    throw PipelineError.unreadableAsset("audio track without format description")
                }
                audioSources.append(AudioSource(track: track, format: format, duration: range.duration))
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
        videoInput.transform = preferredTransform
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

        // Passthrough is decided by the writer, not by a hard-coded list.
        var audioInputs: [AVAssetWriterInput] = []
        for source in audioSources {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: source.format)
            guard writer.canAdd(input) else {
                throw PipelineError.audioPassthroughImpossible(
                    format: fourccString(CMFormatDescriptionGetMediaSubType(source.format)),
                    container: recipe.container.rawValue)
            }
            writer.add(input)
            audioInputs.append(input)
        }

        // --- Readers: video decoded to the measured pixel format; audio compressed, untouched ---
        let videoReader = try AVAssetReader(asset: asset)
        // Start at the first real content, so an empty leading edit does not
        // make the decoder synthesize a frame at t = 0.
        videoReader.timeRange = CMTimeRange(start: videoStart, end: trackRange.end)
        var readerSettings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: candidate.osType]
        if stage != nil {
            // The chain wraps the decoded planes as Metal textures: zero-copy needs IOSurface backing.
            readerSettings[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
            readerSettings[kCVPixelBufferMetalCompatibilityKey as String] = true
        }
        let videoOutput = AVAssetReaderTrackOutput(track: vtrack, outputSettings: readerSettings)
        guard videoReader.canAdd(videoOutput) else { throw PipelineError.readerFailed("cannot add video output") }
        videoReader.add(videoOutput)

        var readers = [videoReader]
        var audioOutputs: [AVAssetReaderTrackOutput] = []
        if !audioSources.isEmpty {
            let audioReader = try AVAssetReader(asset: asset)
            for source in audioSources {
                let output = AVAssetReaderTrackOutput(track: source.track, outputSettings: nil)
                guard audioReader.canAdd(output) else { throw PipelineError.readerFailed("cannot add audio output") }
                audioReader.add(output)
                audioOutputs.append(output)
            }
            readers.append(audioReader)
        }
        job.attach(writer: writer, readers: readers)

        for reader in readers {
            guard reader.startReading() else {
                throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "reader failed to start")
            }
        }
        guard let firstVideo = firstSample(videoOutput) else {
            throw PipelineError.readerFailed(videoReader.error?.localizedDescription ?? "no video samples")
        }
        let audioFirst = audioOutputs.map { firstSample($0) }

        // Session starts at the earliest first sample (see `convert` docs).
        var sessionStart = CMSampleBufferGetPresentationTimeStamp(firstVideo)
        for case let buffer? in audioFirst {
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            if CMTimeCompare(pts, sessionStart) < 0 { sessionStart = pts }
        }

        guard writer.startWriting() else {
            throw PipelineError.writeFailed(writer.error?.localizedDescription ?? "writer failed to start")
        }
        writer.startSession(atSourceTime: sessionStart)
        job.markStarted()

        // --- Copy: one serial queue per input, joined by a DispatchGroup ---
        let gate = ProgressGate(progress)
        let total = (trackRange.end - videoStart).seconds
        let startSeconds = videoStart.seconds
        var mapper: (@Sendable (CMSampleBuffer) throws -> CMSampleBuffer)?
        if let activeStage = stage {
            mapper = { @Sendable sample in try activeStage.map(sample) }
        }
        let videoLane = Lane(name: "video", output: videoOutput, input: videoInput, writer: writer,
                             first: firstVideo, onSample: { sample, index in
            try hooks?.onVideoSample?(index)
            if total > 0 {
                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                gate.report((pts - startSeconds) / total)
            }
        }, mapSample: mapper)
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

        let framesAppended = videoLane.count
        if let sourceFrames = report.frameCount, sourceFrames != framesAppended {
            throw PipelineError.sourceFrameCountMismatch(source: sourceFrames, appended: framesAppended)
        }

        // Session end: the source video track's own end (the authority). Decoded
        // sample buffers carry no reliable duration, so `last PTS + duration`
        // would cut the final reordered frame (the 90 → 89 H.264 failure). Audio
        // lanes contribute their real packet end if it reaches further.
        var sessionEnd = CMTimeCompare(trackRange.end, videoLane.maxEnd) > 0 ? trackRange.end : videoLane.maxEnd
        for lane in lanes.dropFirst() where lane.maxEnd.isValid && CMTimeCompare(lane.maxEnd, sessionEnd) > 0 {
            sessionEnd = lane.maxEnd
        }
        writer.endSession(atSourceTime: sessionEnd)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw PipelineError.writeFailed(writer.error?.localizedDescription ?? "writer ended in status \(writer.status.rawValue)")
        }
        try hooks?.afterFinish?()
        if Task.isCancelled { throw PipelineError.cancelled }

        // --- Verify from disk ---
        let verified = try await verify(part: part, recipe: recipe, candidate: candidate, report: report,
                                        expected: expected, audioSources: audioSources,
                                        framesAppended: framesAppended,
                                        expectedSize: geometry.map { ($0.outW, $0.outH) })

        // --- Publish: never replace silently, never leave a half file ---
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
        succeeded = true
        gate.report(1, force: true)

        return ConvertResult(
            outputURL: destination,
            framesWritten: framesAppended,
            sourceDuration: report.duration,
            writtenDuration: verified,
            pixelFormat: candidate.osType,
            audioPassedThrough: !audioInputs.isEmpty,
            assumedColorFields: assumed
        )
    }

    /// Re-reads the finished part file. Returns the verified video duration.
    private static func verify(part: URL, recipe: Recipe, candidate: PixelFormatCandidate,
                               report: ProbeReport,
                               expected: (primaries: String?, transfer: String?, matrix: String?),
                               audioSources: [AudioSource], framesAppended: Int,
                               expectedSize: (width: Int, height: Int)?) async throws -> Double {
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
        let reader = try AVAssetReader(asset: output)
        let sampleOutput = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(sampleOutput)
        guard reader.startReading() else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "cannot read back output")
        }
        var written = 0
        while let buffer = sampleOutput.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(buffer) > 0 { written += 1 }
        }
        guard reader.status == .completed else {
            throw PipelineError.readerFailed(reader.error?.localizedDescription ?? "output read-back did not complete")
        }
        guard written == framesAppended else {
            throw PipelineError.frameCountMismatch(appended: framesAppended, written: written)
        }

        // Duration: video content vs video content. The output track's timeRange
        // includes a leading empty edit (a preserved A/V offset), which is not
        // content; the source side (Probe) excludes it the same way.
        let writtenStart = try await contentStart(of: track)
        let writtenDuration = (range.end - writtenStart).seconds
        let tolerance = max(1.5 / (report.fps ?? 24), 0.05)
        guard abs(writtenDuration - report.duration) <= tolerance else {
            throw PipelineError.durationMismatch(source: report.duration, written: writtenDuration)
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

        // Audio: every source track present, same codec, same length ± 1 packet.
        let outAudio = try await output.loadTracks(withMediaType: .audio)
        guard outAudio.count == audioSources.count else {
            throw PipelineError.audioMismatch("output has \(outAudio.count) audio tracks, expected \(audioSources.count)")
        }
        for (source, outTrack) in zip(audioSources, outAudio) {
            let (outFormats, outRange) = try await outTrack.load(.formatDescriptions, .timeRange)
            guard let outFormat = outFormats.first,
                  CMFormatDescriptionGetMediaSubType(outFormat) == CMFormatDescriptionGetMediaSubType(source.format)
            else { throw PipelineError.audioMismatch("audio codec changed") }
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(source.format)?.pointee
            let rate = (asbd?.mSampleRate ?? 0) > 0 ? asbd!.mSampleRate : 48_000
            let packet = Double(max(asbd?.mFramesPerPacket ?? 1, 1)) / rate
            let delta = abs(outRange.duration.seconds - source.duration.seconds)
            guard delta <= packet else {
                throw PipelineError.audioMismatch(
                    "duration \(outRange.duration.seconds) s vs source \(source.duration.seconds) s (allowed \(packet) s)")
            }
        }
        return writtenDuration
    }
}

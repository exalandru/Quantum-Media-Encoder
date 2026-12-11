import Foundation

/// One line of a job's engine log: what happened, when, and at which stage. A conversion emits a handful
/// (never one per frame), in this stage order: probe, plan, filter, write, encode, read, verify, publish.
/// A failure adds an event at the stage where it happened with the error text, then one more that says
/// whether the `.part` file was removed. `PipelineError.stage` names that stage for the error itself.
public struct PipelineEvent: Codable, Sendable, Equatable {
    public enum Stage: String, Codable, Sendable, CaseIterable {
        case probe, plan, read, filter, encode, write, verify, publish
    }

    public var date: Date
    public var stage: Stage
    public var message: String

    public init(date: Date = Date(), stage: Stage, message: String) {
        self.date = date
        self.stage = stage
        self.message = message
    }
}

/// Collects and forwards events; remembers the stage reached so a failure without an intrinsic stage
/// (cancel, a foreign error) lands where the job was.
final class EventLog: @unchecked Sendable {
    private let sink: (@Sendable (PipelineEvent) -> Void)?
    private let lock = NSLock()
    private var reached = PipelineEvent.Stage.probe

    init(_ sink: (@Sendable (PipelineEvent) -> Void)?) { self.sink = sink }

    var stage: PipelineEvent.Stage { lock.lock(); defer { lock.unlock() }; return reached }

    func emit(_ stage: PipelineEvent.Stage, _ message: String) {
        lock.lock(); reached = stage; lock.unlock()
        sink?(PipelineEvent(stage: stage, message: message))
    }

    /// Records the failure and whether the `.part` is gone. Returns the error to throw: a not-writable error
    /// learns where the `.part` is stuck, if it could not be removed.
    func failed(_ error: Error, url: URL, destination: URL) -> Error {
        let part = partURL(for: destination)
        let aliasesSource = isSameFile(url, part)
        let leftBehind = !aliasesSource && FileManager.default.fileExists(atPath: part.path)
        var result = error
        if case PipelineError.destinationNotWritable(let folder, _) = error, leftBehind {
            result = PipelineError.destinationNotWritable(folder: folder, partLeftAt: part.path)
        }
        let stage = (error as? PipelineError)?.stage ?? stage
        let text = (result as? LocalizedError)?.errorDescription ?? result.localizedDescription
        emit(stage, "Failed: \(text)")
        if aliasesSource {
            emit(stage, "No .part file was created (the destination collides with the source, which was not touched).")
        } else if leftBehind {
            emit(stage, "The .part file could NOT be removed and is still at \(part.path).")
        } else {
            emit(stage, "The .part file was removed; nothing is left at the destination.")
        }
        return result
    }
}

extension PipelineError {
    /// The stage this error is raised in (the same stage its failure event carries). Nil for `.cancelled`,
    /// which can happen anywhere: its failure event lands at the stage the job had reached.
    public var stage: PipelineEvent.Stage? {
        switch self {
        case .unreadableAsset, .unsupportedSource:
            return .probe
        case .destinationIsSource, .destinationExists, .containerCodecUnsupported, .pixelFormatUnsupported,
             .conformUnsupported, .colorTagsIncomplete, .colorRangeConflict, .invalidGeometry,
             .colorConversionUnsupported, .unsupportedChromaLocation, .trimInvalid, .trimDurationInvalid,
             .trimStartBeyondSource, .trimYieldsNoFrames, .audioChannelsUnsupported, .audioBitrateUnsupported,
             .audioTranscodeUnsupported, .remuxOptionConflict, .remuxAudioTranscodeUnsupported,
             .rateControlUnsupported, .bitrateOutOfRange, .keyframeIntervalOutOfRange, .hdrNeedsTenBitOutput,
             .hdrToSDRUnsupported, .hdrMatrixChangeUnsupported, .dolbyVisionBaseLayerUnsupported, .bitDepthUnsupported:
            return .plan
        case .readerFailed, .sourceFrameCountMismatch:
            return .read
        case .filterChainUnavailable:
            return .filter
        case .writeFailed, .audioPassthroughImpossible, .destinationVolumeFull, .destinationNotWritable:
            return .write
        case .outputFormatMismatch, .frameCountMismatch, .durationMismatch, .audioMismatch, .colorTagsMismatch,
             .colorTagsUnreadable, .audioTrimRequiresTranscode, .conformMismatch, .remuxDataMismatch,
             .keyframeIntervalExceeded, .hdrMetadataMismatch:
            return .verify
        case .cancelled:
            return nil
        }
    }
}

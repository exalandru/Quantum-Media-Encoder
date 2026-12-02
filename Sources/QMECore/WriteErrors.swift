import Foundation
import AVFoundation

/// Turns what AVFoundation / the file system reports for a failed write into the typed cases a user can act
/// on: the destination volume is full, or the destination folder is not writable.
enum WriteErrors {
    /// The error and every error nested under it (`NSUnderlyingErrorKey`).
    static func chain(_ error: Error) -> [NSError] {
        var result: [NSError] = []
        var current: NSError? = error as NSError
        while let e = current, result.count < 8 {
            result.append(e)
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }

    static func isDiskFull(_ error: Error) -> Bool {
        chain(error).contains { e in
            (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC))
                || (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError)
                || (e.domain == AVFoundationErrorDomain && e.code == AVError.diskFull.rawValue)
        }
    }

    static func isPermission(_ error: Error) -> Bool {
        chain(error).contains { e in
            (e.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM), Int(EROFS)].contains(e.code))
                || (e.domain == NSCocoaErrorDomain && [NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(e.code))
        }
    }

    /// Bytes free on the volume holding `folder` (nil when it cannot be read).
    static func freeBytes(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// `error` is whatever the writer / file system reported; `folder` the destination folder. When the error
    /// itself is not conclusive (AVFoundation often reports a generic "cannot save"), the disk is asked: a
    /// volume with under 1 MB free is full, a folder that is not writable is not writable.
    static func classify(_ error: Error?, folder: URL, detail: String) -> PipelineError {
        let text = error?.localizedDescription ?? "unknown error"
        if let error {
            if isDiskFull(error) { return .destinationVolumeFull(folder: folder.path) }
            if isPermission(error) { return .destinationNotWritable(folder: folder.path, partLeftAt: nil) }
        }
        if let free = freeBytes(at: folder), free < 1_000_000 { return .destinationVolumeFull(folder: folder.path) }
        if !FileManager.default.isWritableFile(atPath: folder.path) {
            return .destinationNotWritable(folder: folder.path, partLeftAt: nil)
        }
        return .writeFailed("\(detail): \(text)")
    }
}

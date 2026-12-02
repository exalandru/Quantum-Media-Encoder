import Foundation
import AVFoundation
import CoreMedia

/// Repairs what `AVAssetExportSession` (passthrough) writes for an AAC track whose priming is only implicit.
///
/// Measured on a non-Apple MP4 (`drive.mp4`, no audio edit list; AVFoundation presents it as media minus the
/// 2112 priming samples): the export writes the edit list `media_time 0, duration = presented length` (50.323 s)
/// and the first packet still carries the reader's implicit `TrimDurationAtStart = 2112`. The samples that
/// decode are the source's (same count, same start), but AVFoundation declares the track's range as
/// edit duration minus the implicit priming again: 50.279 s, 43 ms short, the same double removal the writer
/// path had. (Stating the skip as `media_time = 2112` instead was measured and is WRONG: the packet trim is
/// then applied on top, the sound moves 44 ms early and loses 2112 samples.)
///
/// What does present exactly like the source is the edit list the writer path produces after the start trim is
/// dropped: `media_time 0` with the edit running to the end of the media, i.e. the presented length plus the
/// priming. So after the export the engine lengthens the first non-empty audio edit by the priming (capped at
/// the media's end) for each audio track whose first packet relies on the implicit priming
/// (`AudioPlanner.startTrimIsImplicit`), and lets the track and movie durations cover it. A header-only,
/// size-preserving in-place write on the unpublished `.part`; no sample data moves, the video track is
/// untouched. Verification re-reads the file with AVFoundation.
enum AudioEditPatch {
    /// Returns how many audio tracks were repaired.
    static func restoreImplicitPriming(of url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        var priming: [Int32: CMTime] = [:]
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let formats = try await track.load(.formatDescriptions)
            guard let format = formats.first, CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC else { continue }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(output) else { continue }
            reader.add(output)
            guard reader.startReading() else { continue }
            var first: CMSampleBuffer?
            while let buffer = output.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(buffer) > 0 { first = buffer; break } }
            reader.cancelReading()
            guard let first, AudioPlanner.startTrimIsImplicit(first),
                  let value = CMGetAttachment(first, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil)
            else { continue }
            let trim = CMTimeMakeFromDictionary(unsafeDowncast(value as AnyObject, to: CFDictionary.self))
            if trim.isValid, trim.seconds > 0 { priming[track.trackID] = trim }
        }
        guard !priming.isEmpty else { return 0 }
        return try patch(url, priming: priming)
    }

    // MARK: - In-place header patch

    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 { b[i ..< i + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { b[i ..< i + 8].reduce(0) { $0 << 8 | UInt64($1) } }
    private static func be(_ value: UInt64, bytes: Int) -> Data {
        Data((0 ..< bytes).map { UInt8((value >> UInt64(8 * (bytes - 1 - $0))) & 0xFF) })
    }

    private static func children(_ b: [UInt8], _ range: Range<Int>) -> [(type: String, payload: Range<Int>)] {
        var result: [(String, Range<Int>)] = []
        var i = range.lowerBound
        while i + 8 <= range.upperBound {
            var length = Int(u32(b, i))
            let type = String(decoding: b[i + 4 ..< i + 8], as: UTF8.self)
            var header = 8
            if length == 1 {
                guard i + 16 <= range.upperBound else { break }
                length = Int(truncatingIfNeeded: u64(b, i + 8)); header = 16
            } else if length == 0 { length = range.upperBound - i }
            guard length >= header, i + length <= range.upperBound else { break }
            result.append((type, i + header ..< i + length))
            i += length
        }
        return result
    }

    /// (offset in `b`, width in bytes) of a version-dependent field.
    private typealias Field = (at: Int, width: Int)

    private static func read(_ b: [UInt8], _ f: Field) -> UInt64 { f.width == 8 ? u64(b, f.at) : UInt64(u32(b, f.at)) }

    private static func patch(_ url: URL, priming: [Int32: CMTime]) throws -> Int {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        var offset: UInt64 = 0
        while offset + 8 <= size {
            try handle.seek(toOffset: offset)
            guard let head = try handle.read(upToCount: 16), head.count >= 8 else { return 0 }
            let bytes = [UInt8](head)
            var length = UInt64(u32(bytes, 0)), header: UInt64 = 8
            if length == 1 { guard bytes.count >= 16 else { return 0 }; length = u64(bytes, 8); header = 16 }
            else if length == 0 { length = size - offset }
            guard length >= header, offset + length <= size else { return 0 }
            guard String(decoding: bytes[4 ..< 8], as: UTF8.self) == "moov" else { offset += length; continue }

            try handle.seek(toOffset: offset + header)
            guard let moov = try handle.read(upToCount: Int(length - header)), moov.count == Int(length - header) else { return 0 }
            let b = [UInt8](moov)
            let top = children(b, 0 ..< b.count)
            guard let mvhd = top.first(where: { $0.type == "mvhd" })?.payload else { return 0 }
            let mvVersion = b[mvhd.lowerBound]
            let movieScaleAt = mvhd.lowerBound + (mvVersion == 1 ? 20 : 12)
            let movieDuration: Field = (movieScaleAt + 4, mvVersion == 1 ? 8 : 4)
            let movieScale = Double(u32(b, movieScaleAt))
            guard movieScale > 0 else { return 0 }
            var writes: [(Int, Data)] = []
            var patched = 0
            var newMovieDuration = read(b, movieDuration)

            for trak in top where trak.type == "trak" {
                var id: Int32?, isAudio = false, mediaScale = 0.0, mediaDuration = 0.0
                var tkhdDuration: Field?, elst: Range<Int>?
                for child in children(b, trak.payload) {
                    switch child.type {
                    case "tkhd":
                        let p = child.payload.lowerBound
                        let v1 = b[p] == 1
                        if p + (v1 ? 32 : 24) <= child.payload.upperBound {
                            id = Int32(bitPattern: u32(b, p + (v1 ? 20 : 12)))
                            tkhdDuration = (p + (v1 ? 28 : 20), v1 ? 8 : 4)
                        }
                    case "mdia":
                        for m in children(b, child.payload) {
                            if m.type == "hdlr", m.payload.lowerBound + 12 <= m.payload.upperBound {
                                isAudio = String(decoding: b[m.payload.lowerBound + 8 ..< m.payload.lowerBound + 12], as: UTF8.self) == "soun"
                            } else if m.type == "mdhd" {
                                let p = m.payload.lowerBound
                                let v1 = b[p] == 1
                                let f: Field = (p + (v1 ? 24 : 16), v1 ? 8 : 4)
                                if f.at + f.width <= m.payload.upperBound {
                                    mediaScale = Double(u32(b, p + (v1 ? 20 : 12)))
                                    mediaDuration = Double(read(b, f))
                                }
                            }
                        }
                    case "edts":
                        elst = children(b, child.payload).first { $0.type == "elst" }?.payload
                    default: break
                    }
                }
                guard isAudio, let id, let trim = priming[id], mediaScale > 0, let elst, let tkhdDuration, elst.count >= 8 else { continue }
                let version = b[elst.lowerBound]
                let count = Int(u32(b, elst.lowerBound + 4))
                let entry = version == 1 ? 20 : 12
                let durationWidth = version == 1 ? 8 : 4
                var i = elst.lowerBound + 8
                var total: UInt64 = 0
                var extended = false
                for _ in 0 ..< count {
                    guard i + entry <= elst.upperBound else { break }
                    let timeAt = version == 1 ? i + 8 : i + 4
                    let mediaTime: Int64 = version == 1 ? Int64(bitPattern: u64(b, timeAt)) : Int64(Int32(bitPattern: u32(b, timeAt)))
                    let duration = durationWidth == 8 ? u64(b, i) : UInt64(u32(b, i))
                    total += duration
                    if mediaTime == 0, !extended {
                        // The edit runs from the start of the media: let it run to the end of the media at most.
                        let mediaEnd = UInt64((mediaDuration / mediaScale * movieScale).rounded(.down))
                        let wanted = duration + UInt64((trim.seconds * movieScale).rounded())
                        let new = min(wanted, mediaEnd)
                        if new > duration {
                            writes.append((i, be(new, bytes: durationWidth)))
                            total += new - duration
                            extended = true
                            patched += 1
                        }
                    }
                    if mediaTime != -1 { extended = true }   // only the first non-empty edit is a candidate
                    i += entry
                }
                if extended, patched > 0 {
                    if total > read(b, tkhdDuration) { writes.append((tkhdDuration.at, be(total, bytes: tkhdDuration.width))) }
                    newMovieDuration = max(newMovieDuration, total)
                }
            }
            if newMovieDuration > read(b, movieDuration) { writes.append((movieDuration.at, be(newMovieDuration, bytes: movieDuration.width))) }
            for (at, data) in writes {
                try handle.seek(toOffset: offset + header + UInt64(at))
                try handle.write(contentsOf: data)
            }
            return patched
        }
        return 0
    }
}

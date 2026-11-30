import Foundation
import AVFoundation
import AppKit
import Quartz
import UniformTypeIdentifiers
import CoreVideo
import QMECore
import QMEAppModel

// MARK: - Formatting

enum Fmt {
    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
    static func left(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s >= 3600 { return "\(s / 3600)h\(String(format: "%02d", (s % 3600) / 60))m" }
        if s >= 60 { return "\(s / 60)m\(String(format: "%02d", s % 60))s" }
        return "\(s)s"
    }
    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter(); f.countStyle = .file; return f.string(fromByteCount: n)
    }
    static func fps(_ v: Double) -> String {
        let r = (v * 100).rounded() / 100
        return r == r.rounded() ? String(format: "%.0f", r) : String(format: "%.2f", r)
    }
    static func shortPrimaries(_ p: String) -> String {
        if p == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String) { return "bt709" }
        if p == (kCVImageBufferColorPrimaries_P3_D65 as String) { return "p3" }
        if p == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) { return "bt2020" }
        return p.lowercased()
    }
    static func realtime(_ v: Double) -> String { String(format: "%.1f× realtime", v) }
}

// MARK: - Hardware

enum Hardware {
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    /// Real chip name (e.g. "M3 Ultra"); falls back to the model identifier.
    static var chip: String {
        if let brand = sysctlString("machdep.cpu.brand_string"), !brand.isEmpty {
            return brand.replacingOccurrences(of: "Apple ", with: "")
        }
        return sysctlString("hw.model") ?? "Mac"
    }
    static var tag: String { "VideoToolbox · \(chip)" }
}

// MARK: - Output naming

enum OutputNaming {
    /// `<name> – <codec>.<ext>` next to the source or in `folder`; `… 2`, `… 3` if taken. Never the source itself.
    static func plannedURL(source: URL, folder: URL?, settings: JobSettings) -> URL {
        let dir = folder ?? source.deletingLastPathComponent()
        // Copy video has no codec to name: "<name> – copy.<ext>".
        let base = "\(source.deletingPathExtension().lastPathComponent) – \(settings.copyVideo ? "copy" : settings.codec.label)"
        let ext = settings.container.rawValue
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while fm.fileExists(atPath: candidate.path) || candidate.standardizedFileURL == source.standardizedFileURL {
            candidate = dir.appendingPathComponent("\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}

// MARK: - Dropped / chosen URLs

enum FileCollector {
    static let movieExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Splits chosen / dropped URLs: files pass straight through (the probe decides); folders open the import sheet.
    @concurrent
    static func partition(_ urls: [URL]) async -> (files: [URL], folders: [URL]) {
        var files: [URL] = [], folders: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue { folders.append(url) } else { files.append(url) }
        }
        return (files, folders)
    }
}

// MARK: - Thumbnails

struct ThumbnailImage: @unchecked Sendable { let cgImage: CGImage }

enum Thumbnails {
    /// One real frame, ~10% into the file, sized for the card (`Theme.thumbW` pt × backing scale). Runs off the main actor.
    @concurrent
    static func make(url: URL, duration: Double?, scale: CGFloat) async -> ThumbnailImage? {
        let asset = AVURLAsset(url: url)
        let total: Double
        if let duration, duration > 0 { total = duration }
        else if let d = try? await asset.load(.duration).seconds, d.isFinite { total = d }
        else { total = 0 }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let side = Theme.thumbW * scale
        generator.maximumSize = CGSize(width: side, height: side)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let time = CMTime(seconds: total * 0.1, preferredTimescale: 600)
        guard let result = try? await generator.image(at: time) else { return nil }
        return ThumbnailImage(cgImage: result.image)
    }
    static let sampleFraction = 0.1
}

enum Filmstrip {
    /// Frames across the trim bar.
    static let count = 10

    /// `count` frames at the middle of equal slices of the file (keyframe tolerance: fast, not frame exact).
    /// Runs off the main actor; the scheduler admits one file at a time per slot.
    @concurrent
    static func make(url: URL, duration: Double, scale: CGFloat) async -> [ThumbnailImage] {
        guard duration > 0 else { return [] }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let side = 160 * scale
        generator.maximumSize = CGSize(width: side, height: side)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let times = (0..<count).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(count), preferredTimescale: 600) }
        var out: [ThumbnailImage] = []
        for t in times {
            if Task.isCancelled { break }
            if let r = try? await generator.image(at: t) { out.append(ThumbnailImage(cgImage: r.image)) }
            else if let last = out.last { out.append(last) }
        }
        return out.count == count ? out : []
    }
}

// MARK: - Quick Look

@MainActor
final class QuickLook: NSObject, QLPreviewPanelDataSource {
    static let shared = QuickLook()
    private var items: [NSURL] = []

    func preview(_ url: URL) {
        items = [url as NSURL]
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { MainActor.assumeIsolated { items.count } }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { items[index] }
    }
}

// MARK: - Errors in plain language

enum Plain {
    static func probeFailure(_ error: Error) -> String {
        if let e = error as? ProbeError {
            switch e {
            case .unsupportedContainer(let ext): return "“.\(ext)” files are not supported in this version. Nothing will be written."
            case .noVideoTrack: return "No video track found in this file. Nothing will be written."
            case .unreadableAsset(let m): return "macOS cannot read this file (\(m)). Nothing will be written."
            }
        }
        return "Could not inspect this file: \(error.localizedDescription)"
    }
    static func refusal(_ report: ProbeReport) -> String {
        if report.warnings.contains(where: { $0.hasPrefix("HDR") }) {
            return "HDR source — not supported in this version. Nothing will be written."
        }
        return (report.warnings.first ?? "Not supported in this version") + ". Nothing will be written."
    }
    static func convertFailure(_ error: Error) -> String {
        if let e = error as? PipelineError, e == .cancelled { return "Cancelled. Nothing was written." }
        return error.localizedDescription
    }
}

import SwiftUI
import AppKit
import QMECore

/// Observable app state — the single source of truth for the UI.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()
    var sourceURL: URL?
    var report: ProbeReport?
    var errorMessage: String?
    var isConverting = false
    var resultMessage: String?
    var codecIndex = 0
    var containerIndex = 0
    var outputPath: URL?
    /// Fraction (0…1) of the source video duration; meaningful while `isConverting`.
    var progress = 0.0
    private var convertTask: Task<Void, Never>?
    private var probeToken = UUID()

    static let codecNames = ["ProRes 422 HQ", "ProRes 4444", "ProRes 4444 XQ", "H.264", "HEVC"]
    static let containerNames = ["MOV", "MP4"]

    func codec() -> OutputCodec {
        switch codecIndex {
        case 0: return .proRes422HQ
        case 1: return .proRes4444
        case 2: return .proRes4444XQ
        case 3: return .h264
        default: return .hevc
        }
    }

    func container() -> OutputContainer {
        switch containerIndex {
        case 0: return .mov
        default: return .mp4
        }
    }

    func openFile() {
        let panel = NSOpenPanel()
        panel.title = "Open media"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .video, .audio]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openURL(url)
    }

    func openURL(_ url: URL) {
        guard !isConverting else { return }
        sourceURL = url
        resultMessage = nil
        errorMessage = nil
        report = nil
        outputPath = nil
        // Probe runs off the main actor; a newer open supersedes an older probe.
        let token = UUID()
        probeToken = token
        Task {
            do {
                let probed = try await Pipeline.probe(url)
                guard probeToken == token else { return }
                report = probed
                if !probed.supported {
                    errorMessage = probed.warnings.joined(separator: "; ")
                }
            } catch {
                guard probeToken == token else { return }
                errorMessage = "probe failed: \(error.localizedDescription)"
            }
        }
    }

    /// `<name> - <codec>.<ext>` in the source's folder: can never equal the
    /// source's own name, so the default output never collides with the source.
    static func defaultOutputURL(source: URL, codecLabel: String, container: OutputContainer) -> URL {
        let safeLabel = codecLabel.replacingOccurrences(of: "/", with: "-")
        return source.deletingLastPathComponent()
            .appendingPathComponent("\(source.deletingPathExtension().lastPathComponent) - \(safeLabel).\(container.rawValue)")
    }

    func convert() {
        guard let url = sourceURL, !isConverting else { return }
        isConverting = true
        progress = 0
        errorMessage = nil
        resultMessage = nil
        let codec = codec()
        let container = container()
        let destination = Self.defaultOutputURL(source: url, codecLabel: Self.codecNames[codecIndex], container: container)
        outputPath = destination
        let recipe = Recipe(container: container, codec: codec, audio: .passthrough)
        // The engine call is `@concurrent`: encoding never runs on the main actor.
        // No overwrite is ever requested implicitly: an existing file is a typed error.
        convertTask = Task {
            do {
                let result = try await Pipeline.convert(url: url, recipe: recipe, destination: destination,
                                                        overwrite: false) { fraction in
                    Task { @MainActor in AppModel.shared.progress = fraction }
                }
                resultMessage = "OK frames=\(result.framesWritten) source=\(String(format: "%.2f", result.sourceDuration))s written=\(String(format: "%.2f", result.writtenDuration))s audio=\(result.audioPassedThrough)"
            } catch PipelineError.cancelled {
                resultMessage = nil
                errorMessage = "Cancelled — no output written"
                outputPath = nil
            } catch {
                errorMessage = "convert failed: \(error.localizedDescription)"
            }
            isConverting = false
            convertTask = nil
        }
    }

    func cancel() {
        convertTask?.cancel()
    }
}

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CoreVideo
import QMECore

enum QueueFilter: String, CaseIterable, Identifiable {
    case all = "All", active = "Active", done = "Done", failed = "Failed"
    var id: String { rawValue }
}

/// Observable app state: the single source of truth for the UI. Engine calls never run on the main actor.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    var jobs: [Job] = []
    var selection: Set<UUID> = []
    var filter: QueueFilter = .all
    var queueRunning = false
    var inspectorOpen = true
    var newFilesPresetID = Preset.default.id
    private var anchor: UUID?
    private var runningTask: Task<Void, Never>?

    init() {
        // Capture/QA aid: `--start-queue` starts the queue as soon as files arrive.
        if CommandLine.arguments.contains("--start-queue") { queueRunning = true }
    }

    // MARK: Derived

    func count(_ state: JobState) -> Int { jobs.filter { $0.state == state }.count }
    func count(_ f: QueueFilter) -> Int { jobs.filter { matches($0, f) }.count }
    func matches(_ job: Job, _ f: QueueFilter) -> Bool {
        switch f {
        case .all: true
        case .active: job.state == .probing || job.state == .waiting || job.state == .running
        case .done: job.state == .done
        case .failed: job.state == .failed || job.state == .refused
        }
    }
    var visibleJobs: [Job] { jobs.filter { matches($0, filter) } }
    var running: Job? { jobs.first { $0.state == .running } }
    var selectedJobs: [Job] { jobs.filter { selection.contains($0.id) } }
    var editableSelection: [Job] { selectedJobs.filter(\.isEditable) }
    var showInspector: Bool { inspectorOpen && !jobs.isEmpty }
    var hasWaiting: Bool { jobs.contains { $0.state == .waiting } }
    var hasFinished: Bool { jobs.contains { $0.state.isFinished } }

    var newFilesPreset: Preset { Preset.find(newFilesPresetID) }

    // MARK: Adding files

    func addFilesPanel() {
        let panel = NSOpenPanel()
        panel.title = "Add media"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    func addFolderPanel() {
        let panel = NSOpenPanel()
        panel.title = "Add a folder of movies"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    func add(_ urls: [URL]) {
        Task {
            let files = await FileCollector.expand(urls)
            for url in files { enqueue(url) }
        }
    }

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for p in fileProviders { if let u = await loadURL(p) { urls.append(u) } }
            add(urls)
        }
        return true
    }

    private func loadURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
        }
    }

    private func enqueue(_ url: URL) {
        let job = Job(url: url, preset: newFilesPreset)
        jobs.append(job)
        if selection.isEmpty { selection = [job.id]; anchor = job.id }
        Task {
            do {
                let report = try await Pipeline.probe(url)
                job.report = report
                if report.supported { job.state = .waiting } else {
                    job.state = .refused
                    job.reason = Plain.refusal(report)
                }
            } catch {
                job.state = .refused
                job.reason = Plain.probeFailure(error)
            }
            pump()
            if let img = await Thumbnails.make(url: url, duration: job.report?.duration) {
                job.thumbnail = NSImage(cgImage: img.cgImage, size: .zero)
            }
        }
    }

    // MARK: Selection

    func select(_ job: Job, command: Bool, shift: Bool) {
        let list = visibleJobs
        if shift, let anchor, let a = list.firstIndex(where: { $0.id == anchor }), let b = list.firstIndex(where: { $0.id == job.id }) {
            let range = list[min(a, b)...max(a, b)].map(\.id)
            selection = command ? selection.union(range) : Set(range)
        } else if command {
            if selection.contains(job.id) { selection.remove(job.id) } else { selection.insert(job.id) }
            anchor = job.id
        } else {
            selection = [job.id]; anchor = job.id
        }
    }

    // MARK: Queue control

    func toggleQueue() {
        queueRunning.toggle()
        if queueRunning { pump() }
    }

    /// Starts the next waiting job when the queue is started and nothing is running (one job at a time, in order).
    func pump() {
        guard queueRunning, running == nil else { return }
        if let next = jobs.first(where: { $0.state == .waiting }) {
            start(next)
        } else if !jobs.contains(where: { $0.state == .probing }) {
            queueRunning = false
        }
    }

    private func start(_ job: Job) {
        job.state = .running
        job.progress = 0
        job.startedAt = Date()
        let url = job.url
        let recipe = job.settings.recipe
        let destination = job.plannedOutput
        job.outputURL = destination
        let duration = job.report?.duration ?? 0
        runningTask = Task {
            do {
                // `overwrite` is never requested: an existing file is a typed error.
                let result = try await Pipeline.convert(url: url, recipe: recipe, destination: destination,
                                                        overwrite: false) { fraction in
                    Task { @MainActor in AppModel.shared.updateProgress(job, fraction) }
                }
                finish(job, result: result, duration: duration)
            } catch {
                job.state = .failed
                job.reason = Plain.convertFailure(error)
                job.outputURL = nil
            }
            runningTask = nil
            pump()
        }
    }

    func updateProgress(_ job: Job, _ fraction: Double) {
        guard job.state == .running, let started = job.startedAt, let d = job.report?.duration else { return }
        job.progress = fraction
        let elapsed = Date().timeIntervalSince(started)
        guard elapsed > 0.5, fraction > 0.005 else { return }
        let rate = fraction * d / elapsed
        job.realtime = rate
        job.secondsLeft = rate > 0 ? (1 - fraction) * d / rate : nil
    }

    private func finish(_ job: Job, result: ConvertResult, duration: Double) {
        job.state = .done
        job.progress = 1
        job.framesVerified = result.framesWritten
        job.outputURL = result.outputURL
        job.secondsLeft = nil
        if let started = job.startedAt, duration > 0 {
            job.realtime = duration / max(Date().timeIntervalSince(started), 0.001)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: result.outputURL.path)[.size]) as? NSNumber
        job.outputBytes = size?.int64Value
    }

    func cancel(_ job: Job) {
        guard job.state == .running else { return }
        runningTask?.cancel()
    }

    // MARK: Job actions

    func remove(_ job: Job) {
        guard job.state != .running else { return }
        jobs.removeAll { $0.id == job.id }
        selection.remove(job.id)
    }

    func clearFinished() {
        let ids = Set(jobs.filter { $0.state.isFinished }.map(\.id))
        jobs.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
    }

    /// Retry / Encode again: re-queue a copy (a failed original is replaced; a done original stays).
    func requeue(_ job: Job) {
        guard job.report != nil, job.state == .done || job.state == .failed else { return }
        let copy = Job(url: job.url, preset: job.preset, destinationFolder: job.destinationFolder)
        copy.settings = job.settings
        copy.report = job.report
        copy.thumbnail = job.thumbnail
        copy.state = .waiting
        if let i = jobs.firstIndex(where: { $0.id == job.id }), job.state == .failed {
            jobs[i] = copy
            if selection.remove(job.id) != nil { selection.insert(copy.id) }
        } else {
            jobs.append(copy)
        }
    }

    func quickLook(_ job: Job) {
        QuickLook.shared.preview(job.state == .done ? (job.outputURL ?? job.url) : job.url)
    }

    func showInFinder(_ job: Job) {
        NSWorkspace.shared.activateFileViewerSelecting([job.outputURL ?? job.url])
    }

    // MARK: Inspector edits (apply to every selected editable job)

    func applyPreset(_ preset: Preset) {
        for j in editableSelection { j.presetID = preset.id; j.settings = preset.settings }
    }
    func setCodec(_ codec: OutputCodec) {
        for j in editableSelection {
            j.settings.codec = codec
            if !codec.isAllowed(in: j.settings.container) { j.settings.container = .mov }
        }
    }
    func setContainer(_ c: OutputContainer) {
        for j in editableSelection where j.settings.codec.isAllowed(in: c) { j.settings.container = c }
    }
    func setAudio(_ a: AudioMode) { for j in editableSelection { j.settings.audio = a } }
    func setColor(primaries: String??, transfer: String??, matrix: String??) {
        for j in editableSelection {
            if let p = primaries { j.settings.colorTags.primaries = p }
            if let t = transfer { j.settings.colorTags.transfer = t }
            if let m = matrix { j.settings.colorTags.matrix = m }
        }
    }
    func setDestination(_ url: URL?) { for j in editableSelection { j.destinationFolder = url } }

    func chooseDestinationFolder() {
        let panel = NSOpenPanel()
        panel.title = "Save converted files to"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setDestination(url)
    }
}

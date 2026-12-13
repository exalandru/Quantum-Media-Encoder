import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CoreVideo
import QMECore
import QMEAppModel
import QuantumUpdates

enum QueueFilter: String, CaseIterable, Identifiable {
    case all = "All", active = "Active", done = "Done", failed = "Failed"
    var id: String { rawValue }
}

/// Observable app state: the single source of truth for the UI. Engine calls never run on the main actor.
@MainActor
@Observable
final class AppModel: ProbeSink {
    static let shared = AppModel()
    /// The quiet "Update available" item of the status bar (QuantumUpdates: daily, background, silent offline). QME has no settings
    /// pane: `defaults write com.exalandru.qme quantum.updateCheck.enabled -bool NO` turns the check off.
    @ObservationIgnored let updates = UpdateNotifier.standard(app: .qme)

    var jobs: [Job] = []
    var selection: Set<UUID> = []
    var filter: QueueFilter = .all
    var queueRunning = false
    var inspectorOpen = true
    var newFilesPresetID = Preset.default.id
    var importSheet: ImportSheetModel?
    var presetManagerOpen = false
    /// The job whose Diagnostics sheet is open.
    var diagnosticsJobID: UUID?
    private(set) var presets = PresetLibrary()
    /// Where queue.json / presets.json live (`--store-dir <path>` overrides, a debug aid).
    @ObservationIgnored let storeDirectory: URL
    @ObservationIgnored private let queueStore: TolerantFileStore<StoredJob>
    @ObservationIgnored private let presetStore: TolerantFileStore<Preset>
    /// What the saved queue / presets could not give back (newer version, damaged file, unreadable entries): one line each.
    var storeNotices: [String] = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var writeGate = WriteGate()
    private var anchor: UUID?
    private var runningTask: Task<Void, Never>? {
        didSet { updateAwake() }
    }
    /// Held while a job is encoding (when `keepAwake` is on); the idle-sleep assertion (`ProcessInfo.beginActivity`).
    private var awakeActivity: NSObjectProtocol?
    var keepAwake = true {
        didSet {
            UserDefaults.standard.set(keepAwake, forKey: "keepMacAwake")
            updateAwake()
        }
    }
    @ObservationIgnored private lazy var probeScheduler = ProbeScheduler(sink: self)

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        storeDirectory = StoreLocation.resolve(arguments: CommandLine.arguments, bundleID: Bundle.main.bundleIdentifier,
                                               applicationSupport: support)
        keepAwake = UserDefaults.standard.object(forKey: "keepMacAwake") as? Bool ?? true
        queueStore = TolerantFileStore(url: storeDirectory.appendingPathComponent("queue.json"), arrayKey: "jobs",
                                       version: QueueSnapshot.currentVersion, subject: .queue)
        presetStore = TolerantFileStore(url: storeDirectory.appendingPathComponent("presets.json"), arrayKey: "user",
                                        version: nil, subject: .presets)
        // Capture/QA aid: `--start-queue` starts the queue as soon as files arrive.
        if CommandLine.arguments.contains("--start-queue") { queueRunning = true }
        presets = PresetLibrary(user: presetStore.load())
        restoreQueue()
        storeNotices = [queueStore.notice, presetStore.notice].compactMap { $0 }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.saveNow() }
        }
    }

    // MARK: Persistence

    /// Restores the persisted queue. Running state is not restored: the user starts the queue.
    private func restoreQueue() {
        let snapshot = QueueSnapshot(jobs: queueStore.load())
        guard !snapshot.jobs.isEmpty else { return }
        // A job that was running comes back waiting; the `.part` a killed process leaves behind is removed.
        let restored = LaunchRecovery.recover(snapshot, sourceExists: { FileManager.default.fileExists(atPath: $0) }).jobs
        var probes: [ProbeScheduler.Item] = []
        for r in restored {
            let job = Job(restored: r, library: presets)
            jobs.append(job)
            if r.needsProbe { probes.append(.init(id: job.id, url: job.url)) }
        }
        selection = jobs.first.map { [$0.id] } ?? []
        anchor = jobs.first?.id
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let scheduler = probeScheduler
        if !probes.isEmpty { Task { await scheduler.enqueue(probes, thumbnailScale: scale) } }
    }

    /// Debounced (at most one write per second); every state change that matters calls this.
    func scheduleSave() {
        guard saveTask == nil else { return }
        let wait = max(writeGate.delay(now: Date()), 0.2)
        saveTask = Task {
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        try? queueStore.save(jobs.map(\.stored))
        writeGate.didWrite(at: Date())
    }

    private func savePresets() { try? presetStore.save(presets.user) }

    // MARK: Derived

    func count(_ state: JobState) -> Int { jobs.filter { $0.state == state }.count }
    func count(_ f: QueueFilter) -> Int { jobs.filter { matches($0, f) }.count }
    func matches(_ job: Job, _ f: QueueFilter) -> Bool {
        switch f {
        case .all: true
        case .active: job.state == .queued || job.state == .probing || job.state == .waiting || job.state == .running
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

    var newFilesPreset: Preset { presets.preset(newFilesPresetID) }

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
            let (files, folders) = await FileCollector.partition(urls)
            enqueue(files, preset: newFilesPreset)
            if !folders.isEmpty { openImportSheet(folders) }
        }
    }

    // MARK: Import-from-folder sheet

    /// Folders always open the sheet; a folder arriving while it is open merges into it.
    func openImportSheet(_ folders: [URL]) {
        if let sheet = importSheet { sheet.merge(folders) } else {
            importSheet = ImportSheetModel(folders: folders, presetID: newFilesPresetID)
        }
    }

    func cancelImportSheet() {
        importSheet?.cancelScan()
        importSheet = nil
    }

    /// Checked files become jobs with the sheet's preset, in list order, through the same scheduler as loose files.
    func confirmImportSheet() {
        guard let sheet = importSheet else { return }
        let urls = sheet.selection.checkedFiles.map(\.url)
        let preset = presets.preset(sheet.presetID)
        cancelImportSheet()
        enqueue(urls, preset: preset)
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

    /// Appends one card per file at once and hands the files to the app-wide scheduler (FIFO, bounded).
    /// No per-file task is ever created here.
    private func enqueue(_ urls: [URL], preset: Preset) {
        guard !urls.isEmpty else { return }
        let newJobs = urls.map { Job(url: $0, preset: preset) }
        jobs.append(contentsOf: newJobs)
        if selection.isEmpty, let first = newJobs.first { selection = [first.id]; anchor = first.id }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let items = newJobs.map { ProbeScheduler.Item(id: $0.id, url: $0.url) }
        let scheduler = probeScheduler
        Task { await scheduler.enqueue(items, thumbnailScale: scale) }
        scheduleSave()
    }

    // MARK: Probe results (called by the scheduler on the main actor)

    func probeStarted(_ id: UUID) {
        if let job = job(id), job.state == .queued { job.state = .probing }
    }

    func probeFinished(_ id: UUID, _ result: Result<ProbeReport, any Error>) {
        if let job = job(id) {
            switch result {
            case .success(let report):
                // A restored finished job only gets its report back; an unprobed one gets its real state now.
                let awaiting = job.state == .queued || job.state == .probing || (job.state == .waiting && job.report == nil)
                job.report = report
                if awaiting {
                    if report.supported { job.state = .waiting } else {
                        job.state = .refused
                        job.reason = Plain.refusal(report)
                    }
                }
            case .failure(let error):
                if job.state == .queued || job.state == .probing || job.state == .waiting {
                    job.state = .refused
                    job.reason = Plain.probeFailure(error, sourcePath: job.url.path,
                                                    sourceExists: FileManager.default.fileExists(atPath: job.url.path))
                }
            }
            scheduleSave()
        }
        pump()
    }

    func thumbnailReady(_ id: UUID, _ image: ThumbnailImage) {
        job(id)?.thumbnail = NSImage(cgImage: image.cgImage, size: .zero)
    }

    func filmstripReady(_ id: UUID, _ images: [ThumbnailImage]) {
        job(id)?.filmstrip = images.map { NSImage(cgImage: $0.cgImage, size: .zero) }
    }

    /// Asks the bounded scheduler for the trim bar frames of a probed job (once per job per launch).
    func requestFilmstrip(_ job: Job) {
        guard !job.filmstripRequested, job.filmstrip.isEmpty, let d = job.report?.duration, d > 0 else { return }
        job.filmstripRequested = true
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let scheduler = probeScheduler
        let item = ProbeScheduler.Item(id: job.id, url: job.url, duration: d, filmstrip: true)
        Task { await scheduler.enqueue([item], thumbnailScale: scale) }
    }

    private func job(_ id: UUID) -> Job? { jobs.first { $0.id == id } }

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
        // A restored job waits for its probe report (the source size is needed for the recipe).
        // A job with invalid settings is skipped (never sent to the engine) and runs normally once fixed.
        if let next = jobs.first(where: { $0.state == .waiting && $0.report != nil && $0.issues.isEmpty }) {
            start(next)
        } else if !jobs.contains(where: { $0.state == .probing || $0.state == .queued || ($0.state == .waiting && $0.report == nil) }) {
            queueRunning = false
        }
    }

    private func start(_ job: Job) {
        job.state = .running
        job.progress = 0
        job.reason = nil
        job.startedAt = Date()
        let url = job.url
        let recipe = job.recipe
        let destination = job.plannedOutput
        job.outputURL = destination
        job.events = []
        job.measuredBitrateMbps = nil
        // Written NOW, not debounced: if the process is killed, queue.json must already say "running" and name the
        // output, so the next launch can remove the `.part` this run leaves behind.
        saveNow()
        let duration = job.report?.duration ?? 0
        let log = EventCollector()
        runningTask = Task {
            do {
                // `overwrite` is never requested: an existing file is a typed error.
                let result = try await Pipeline.convert(url: url, recipe: recipe, destination: destination,
                                                        overwrite: false, progress: { fraction in
                    Task { @MainActor in AppModel.shared.updateProgress(job, fraction) }
                }, events: { log.add($0) })
                job.events = Diagnostics.bounded(log.events + Diagnostics.warningEvents(result.warnings))
                finish(job, result: result, duration: duration)
            } catch {
                if isTerminating {
                    // Quit mid-encode: the engine removed its .part; the job runs again next launch.
                    job.state = .waiting
                    job.progress = 0
                    job.realtime = nil
                    job.secondsLeft = nil
                    job.events = []
                } else {
                    job.state = .failed
                    job.reason = Plain.convertFailure(error, sourcePath: url.path,
                                                      sourceExists: FileManager.default.fileExists(atPath: url.path))
                    job.events = Diagnostics.bounded(log.events)
                }
                job.outputURL = nil
            }
            scheduleSave()
            runningTask = nil
            pump()
        }
    }

    /// True while a job is encoding.
    var isEncoding: Bool { runningTask != nil }

    /// Begins the idle-sleep assertion exactly while a job is encoding and `keepAwake` is on.
    private func updateAwake() {
        if runningTask != nil && keepAwake {
            if awakeActivity == nil {
                awakeActivity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "QME is encoding")
            }
        } else {
            if let a = awakeActivity { ProcessInfo.processInfo.endActivity(a); awakeActivity = nil }
        }
    }
    @ObservationIgnored private(set) var isTerminating = false

    /// Quit while encoding: stop starting jobs, cancel the running one and wait for the engine to
    /// finish its cleanup (no final file, no `.part`), then persist the queue. The job is restored
    /// as waiting on the next launch.
    func prepareToTerminate() async {
        isTerminating = true
        queueRunning = false
        if let task = runningTask {
            task.cancel()
            await task.value
        }
        saveNow()
    }

    func updateProgress(_ job: Job, _ fraction: Double) {
        guard job.state == .running, let started = job.startedAt, let d = job.report?.duration else { return }
        job.progress = fraction
        let elapsed = Date().timeIntervalSince(started)
        guard let rate = TimeEstimate.runningRealtime(fraction: fraction, elapsed: elapsed, sourceSeconds: d) else { return }
        job.realtime = rate
        job.secondsLeft = TimeEstimate.secondsLeft(fraction: fraction, elapsed: elapsed)
    }

    /// Measured speeds of finished jobs. A trimmed job is left out: its speed was measured against the whole file.
    var speedSamples: [TimeEstimate.Sample] {
        jobs.compactMap { j in
            guard j.state == .done, let rt = j.realtime else { return nil }
            if let t = j.trim, !(j.report.map { t.isWhole(duration: $0.duration) } ?? false) { return nil }
            return TimeEstimate.Sample(kind: TimeEstimate.Kind(j.settings), realtime: rt)
        }
    }

    /// Estimates of the jobs the header counts as waiting and that will run (invalid ones are skipped by the queue).
    /// A job still being probed or queued has no estimate yet, so the header shows no total until it has one.
    func waitingEstimates() -> [Double?] {
        let samples = speedSamples
        return jobs.compactMap { j -> Double?? in
            switch j.state {
            case .waiting: return j.issues.isEmpty ? .some(j.estimatedSeconds(samples)) : nil
            case .probing, .queued: return .some(nil)
            default: return nil
            }
        }
    }

    private func finish(_ job: Job, result: ConvertResult, duration: Double) {
        job.state = .done
        job.progress = 1
        job.framesVerified = result.framesWritten
        job.conformDropped = result.conformDropped
        job.conformDuplicated = result.conformDuplicated
        job.videoCopied = result.videoCopied
        job.audioTranscoded = result.audioTranscoded
        job.measuredBitrateMbps = result.measuredBitrateMbps
        job.outputURL = result.outputURL
        job.secondsLeft = nil
        if let started = job.startedAt, duration > 0 {
            job.realtime = duration / max(Date().timeIntervalSince(started), 0.001)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: result.outputURL.path)[.size]) as? NSNumber
        job.outputBytes = size?.int64Value
        switch SaveTiming.afterTransition(to: job.state) {
        case .immediate: saveNow()
        case .debounced: scheduleSave()
        }
    }

    func cancel(_ job: Job) {
        guard job.state == .running else { return }
        runningTask?.cancel()
    }

    // MARK: Job actions

    func remove(_ job: Job) {
        guard job.state != .running else { return }
        if job.state == .queued {
            let scheduler = probeScheduler, id = job.id
            Task { await scheduler.cancel(id) }
        }
        jobs.removeAll { $0.id == job.id }
        selection.remove(job.id)
        scheduleSave()
    }

    func clearFinished() {
        let ids = Set(jobs.filter { $0.state.isFinished }.map(\.id))
        jobs.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        scheduleSave()
    }

    /// Retry / Encode again: re-queue a copy (a failed original is replaced; a done original stays).
    func requeue(_ job: Job) {
        guard job.report != nil, job.state == .done || job.state == .failed else { return }
        let copy = Job(url: job.url, preset: presets.preset(job.presetID), destinationFolder: job.destinationFolder)
        copy.presetID = job.presetID
        copy.presetName = job.presetName
        copy.presetDeleted = job.presetDeleted
        copy.presetBaseline = job.presetBaseline
        copy.settings = job.settings
        copy.trim = job.trim
        copy.report = job.report
        copy.thumbnail = job.thumbnail
        copy.state = .waiting
        if let i = jobs.firstIndex(where: { $0.id == job.id }), job.state == .failed {
            jobs[i] = copy
            if selection.remove(job.id) != nil { selection.insert(copy.id) }
        } else {
            jobs.append(copy)
        }
        scheduleSave()
    }

    func quickLook(_ job: Job) {
        QuickLook.shared.preview(job.state == .done ? (job.outputURL ?? job.url) : job.url)
    }

    func showInFinder(_ job: Job) {
        NSWorkspace.shared.activateFileViewerSelecting([job.outputURL ?? job.url])
    }

    // MARK: Inspector edits (apply to every selected editable job)

    private func edit(_ change: (Job) -> Void) {
        for j in editableSelection { change(j) }
        scheduleSave()
    }

    func applyPreset(_ preset: Preset) { edit { assign(preset, to: $0) } }

    private func assign(_ preset: Preset, to j: Job) {
        j.presetID = preset.id
        j.presetName = preset.name
        j.presetDeleted = false
        j.presetBaseline = preset.settings
        j.settings = preset.settings
    }

    func setCodec(_ codec: OutputCodec) {
        edit { j in
            j.settings.copyVideo = false
            j.settings.codec = codec
            if codec.isProRes { j.settings.bitrateMbps = nil; j.settings.keyframeIntervalSeconds = nil }   // ProRes has no rate control
            if !codec.isAllowed(in: j.settings.container) { j.settings.container = .mov }
        }
    }
    func setContainer(_ c: OutputContainer) {
        edit { j in if j.settings.copyVideo || j.settings.codec.isAllowed(in: c) { j.settings.container = c } }
    }
    func setAudio(_ a: AudioMode) {
        edit { j in
            // AAC is refused by Copy video and by more than 8 channels: the inspector disables it, this is the backstop.
            if case .aac = a, j.settings.copyVideo || (j.report?.audioChannels ?? 0) > AACLimits.maxChannels { return }
            j.settings.audio = a
        }
    }

    /// "Copy video" in the codec picker. Everything it cannot combine with is reset (the sections are locked
    /// in the inspector): size & crop, colour tags, constant frame rate, AAC → Copy audio.
    func setCopyVideo() {
        edit { j in
            j.settings.copyVideo = true
            j.settings.conformFPS = nil
            j.settings.geometry = GeometrySettings()
            j.settings.colorTags = ColorTags()
            j.settings.bitrateMbps = nil
            j.settings.keyframeIntervalSeconds = nil
            if case .aac = j.settings.audio { j.settings.audio = .passthrough }
        }
    }

    /// nil = "Same as source". Ignored while Copy video is on (a copy cannot change the rate).
    func setConformFPS(_ fps: Double?) {
        edit { j in if !j.settings.copyVideo || fps == nil { j.settings.conformFPS = fps } }
    }

    /// The trim belongs to ONE job: it is only edited with a single editable job selected.
    func setTrim(_ t: TrimRange?) {
        guard editableSelection.count == 1, let j = editableSelection.first else { return }
        j.trim = t
        scheduleSave()
    }
    /// Mb/s; nil = auto. Only H.264 / HEVC re-encodes have it (the inspector hides the field otherwise).
    func setBitrate(_ mbps: Double?) {
        edit { j in if j.settings.hasRateControl { j.settings.bitrateMbps = mbps } }
    }
    /// Seconds; nil = auto.
    func setKeyframeInterval(_ seconds: Double?) {
        edit { j in if j.settings.hasRateControl { j.settings.keyframeIntervalSeconds = seconds } }
    }

    // MARK: Diagnostics

    var diagnosticsJob: Job? { diagnosticsJobID.flatMap { id in jobs.first { $0.id == id } } }

    func openDiagnostics(_ job: Job) {
        guard job.state == .done || job.state == .failed else { return }
        diagnosticsJobID = job.id
    }

    func closeDiagnostics() { diagnosticsJobID = nil }

    func copyDiagnostics(_ job: Job) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Diagnostics.text(job.diagnosticsInput), forType: .string)
    }

    /// Retry from the sheet: the same action as the card's Retry button, then the sheet closes.
    func retryFromDiagnostics(_ job: Job) {
        guard job.state == .failed else { return }
        closeDiagnostics()
        requeue(job)
    }

    func setColor(primaries: String??, transfer: String??, matrix: String??) {
        edit { j in
            if let p = primaries { j.settings.colorTags.primaries = p }
            if let t = transfer { j.settings.colorTags.transfer = t }
            if let m = matrix { j.settings.colorTags.matrix = m }
        }
    }
    func setGeometry(_ change: @escaping (inout GeometrySettings) -> Void) { edit { change(&$0.settings.geometry) } }
    func setDestination(_ url: URL?) { edit { $0.destinationFolder = url } }

    func chooseDestinationFolder() {
        let panel = NSOpenPanel()
        panel.title = "Save converted files to"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setDestination(url)
    }

    // MARK: User presets

    /// "Save as Preset…": asks for a name (prefilled), stores the job's current settings, and points the selected
    /// editable jobs at the new preset.
    func promptSavePreset(from job: Job) {
        guard let name = Self.askName(title: "Save as Preset", message: "Name for the new preset.",
                                      initial: job.presetName + " (modified)", button: "Save") else { return }
        guard let p = presets.add(name: name, settings: job.settings) else { return }
        savePresets()
        for j in editableSelection where j.settings == job.settings { assign(p, to: j) }
        if job.isEditable { assign(p, to: job) }
        scheduleSave()
    }

    func duplicatePreset(_ id: String) {
        guard presets.duplicate(id) != nil else { return }
        savePresets()
    }

    func promptRenamePreset(_ preset: Preset) {
        guard !preset.isBuiltIn,
              let name = Self.askName(title: "Rename Preset", message: "New name for “\(preset.name)”.",
                                      initial: preset.name, button: "Rename"),
              presets.rename(preset.id, to: name) else { return }
        let newName = presets.find(preset.id)?.name ?? name
        for j in jobs where j.presetID == preset.id { j.presetName = newName }
        savePresets()
        scheduleSave()
    }

    func jobCount(using presetID: String) -> Int { jobs.filter { $0.presetID == presetID }.count }

    /// Jobs that used the preset keep their settings and show "<name> (deleted)"; nothing is switched.
    func promptDeletePreset(_ preset: Preset) {
        guard !preset.isBuiltIn else { return }
        let used = jobCount(using: preset.id)
        let alert = NSAlert()
        alert.messageText = "Delete “\(preset.name)”?"
        alert.informativeText = used == 0 ? "This cannot be undone."
            : "\(used) job\(used == 1 ? "" : "s") use\(used == 1 ? "s" : "") it. They keep their settings and show the preset as “(deleted)”."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        presets.delete(preset.id)
        for j in jobs where j.presetID == preset.id { j.presetDeleted = true }
        savePresets()
        scheduleSave()
    }

    private static func askName(title: String, message: String, initial: String, button: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

/// Collects the engine's events of one run (the engine calls from its own queues).
final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PipelineEvent] = []
    func add(_ e: PipelineEvent) { lock.lock(); stored.append(e); lock.unlock() }
    var events: [PipelineEvent] { lock.lock(); defer { lock.unlock() }; return stored }
}

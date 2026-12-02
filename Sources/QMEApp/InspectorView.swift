import SwiftUI
import QMECore
import QMEAppModel

struct InspectorView: View {
    @Bindable var model: AppModel
    @AppStorage("inspector.openSections") private var openRaw = ""

    private var sel: [Job] { model.selectedJobs }
    private var editable: [Job] { model.editableSelection }
    /// What the controls display: the first editable job, else the first selected one.
    private var focus: Job? { editable.first ?? sel.first }
    private var locked: Bool { editable.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let focus {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.s3) {
                        quick(focus)
                        InspectorSections(model: model, job: focus, jobs: editable, locked: locked, openRaw: $openRaw)
                        if locked {
                            Text("Settings of a running or finished job are locked. Select waiting jobs to change them — several at once if you like.")
                                .font(Theme.fontXS()).foregroundStyle(Theme.faint).lineSpacing(3)
                        }
                    }
                    .padding(Theme.s3)
                }
            } else {
                Spacer()
                Text("Select a job to see its settings.").font(Theme.fontSM()).foregroundStyle(Theme.faint)
                Spacer()
            }
            footer
        }
        .background(Theme.panel)
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(spacing: Theme.s2) {
            HeaderLabel(text: sel.count > 1 ? "Jobs" : "Job")
            Text(sel.count > 1 ? "\(sel.count) selected" : (sel.first?.name ?? "No selection"))
                .font(Theme.fontMD(.semibold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if let t = stateTag { Tag(text: t.0, style: t.1) }
        }
        .padding(.horizontal, Theme.s3).padding(.top, Theme.s4).padding(.bottom, Theme.s3)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
    }

    private var stateTag: (String, TagStyle)? {
        guard let first = sel.first else { return nil }
        if sel.count == 1 {
            switch first.state {
            case .running: return ("running · locked", .acc)
            case .done: return ("done · locked", .live)
            case .failed: return ("failed · locked", .down)
            case .refused: return ("refused", .down)
            default: break
            }
        }
        if editable.contains(where: \.isModified) { return ("modified", .warn) }
        return locked ? ("locked", .plain) : nil
    }

    private var footer: some View {
        HStack(spacing: Theme.s2) {
            Text(scope).font(Theme.fontXS()).foregroundStyle(Theme.faint).frame(maxWidth: .infinity, alignment: .leading)
            Button("Save as Preset…") { if let focus { model.promptSavePreset(from: focus) } }
                .buttonStyle(QMEButtonStyle()).disabled(focus == nil).help("Keep these settings as your own preset")
        }
        .padding(Theme.s3)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private var scope: String {
        switch editable.count {
        case 0: "Edits apply to the selected waiting job(s)"
        case 1: "Presets keep frame rate and audio, not the trim"
        default: "Applies to \(editable.count) selected jobs"
        }
    }

    // MARK: Quick tier

    private func quick(_ job: Job) -> some View {
        VStack(alignment: .leading, spacing: Theme.s3) {
            FieldLabel(title: "Preset") {
                QMEPicker(options: model.presets.all.map { ($0.id, $0.name) }, selected: job.presetID,
                          currentLabel: job.presetLabel + (job.isModified ? " (modified)" : "")) { id in
                    model.applyPreset(model.presets.preset(id))
                }
                .disabled(locked).opacity(locked ? 0.5 : 1)
            }
            FieldLabel(title: "Save to") {
                QMESegmented(items: [SegItem(id: 0, label: "Next to source"),
                                     SegItem(id: 1, label: job.destinationFolder.map { $0.path } ?? "Choose Folder…")],
                             selected: job.destinationFolder == nil ? 0 : 1, full: true) { id in
                    if id == 0 { model.setDestination(nil) } else { model.chooseDestinationFolder() }
                }
                .disabled(locked).opacity(locked ? 0.5 : 1)
            }
            if sel.count > 1 || job.issues.isEmpty { outputCard(job) }
        }
    }

    private func outputCard(_ job: Job) -> some View {
        let shown = job.state == .done || job.state == .running ? (job.outputURL ?? job.plannedOutput) : job.plannedOutput
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                HeaderLabel(text: "Output")
                Spacer()
                if sel.count > 1 { Tag(text: "\(sel.count) files", mono: true) }
            }
            HStack(spacing: 8) {
                Text(shown.lastPathComponent).font(Theme.fontSM(.semibold)).lineLimit(1).truncationMode(.middle)
                if sel.count > 1 { Text("+ \(sel.count - 1)").font(Theme.fontSM()).foregroundStyle(Theme.faint) }
            }
            FlowLayout(spacing: 6) {
                if job.settings.copyVideo {
                    Tag(text: "\(job.report?.videoCodecName ?? "video") (copied)", mono: true)
                    if let r = job.report { Tag(text: "\(r.width)×\(r.height)", mono: true) }
                    if let r = job.report, let fps = r.fps { Tag(text: "\(Fmt.fps(fps))p as source", mono: true) }
                } else {
                    Tag(text: job.settings.codec.label, mono: true)
                    Tag(text: job.settings.codec.streamFact, mono: true)
                    Tag(text: job.outputSizeLabel, mono: true)
                    if let f = job.settings.conformFPS { Tag(text: "\(FrameRates.label(f)) fps constant", mono: true) }
                    else if let r = job.report, let fps = r.fps { Tag(text: "\(Fmt.fps(fps))p", mono: true) }
                    if let t = job.trim, let d = job.report?.duration, !t.isWhole(duration: d), job.trimIssue == nil {
                        Tag(text: String(format: "%.3f s · %d fr", t.duration,
                                         FrameGrid.frameCount(start: t.start, end: t.end, fps: job.gridFPS)), mono: true)
                    }
                    Tag(text: job.effectiveColorSummary ?? "colour: undeclared", mono: true)
                    if let text = job.assumedTagText { JobCard.assumedTag(text) }
                }
                switch job.settings.audio {
                case .passthrough: Tag(text: "audio copy", mono: true)
                case .none: Tag(text: "no audio", mono: true)
                case .aac(let b): Tag(text: "AAC \(b / 1000)k", mono: true)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(Theme.sunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.lineSoft, lineWidth: 1))
    }
}

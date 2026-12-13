import SwiftUI
import QMECore
import QMEAppModel

struct JobCard: View {
    let model: AppModel
    let job: Job
    @State private var hover = false

    private var selected: Bool { model.selection.contains(job.id) }
    private var finished: Bool { job.state.isFinished }

    var body: some View {
        HStack(spacing: 0) {
            ThumbnailView(model: model, job: job, hover: hover)
            VStack(alignment: .leading, spacing: 12) {
                titleRow
                flowRow
                if job.state == .running { progressRow }
                if let note = job.reason, job.state == .failed || job.state == .refused {
                    Text(note).font(Theme.fontSM()).foregroundStyle(Theme.down).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if let metaTags = metaTags, !metaTags.isEmpty {
                    FlowLayout(spacing: 6) { ForEach(metaTags.indices, id: \.self) { metaTags[$0] } }
                }
            }
            .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(minHeight: Theme.thumbH)
        .background(Theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusXl))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusXl)
            .strokeBorder(selected ? Theme.accentLine : (hover ? Theme.line : Theme.lineSoft), lineWidth: selected ? 2 : 1))
        .shadow(color: .black.opacity(hover || selected ? 0.5 : 0.4), radius: hover || selected ? 10 : 1.5, y: hover || selected ? 6 : 1)
        .contentShape(RoundedRectangle(cornerRadius: Theme.radiusXl))
        .onHover { hover = $0 }
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            model.select(job, command: flags.contains(.command), shift: flags.contains(.shift))
        }
    }

    // MARK: Rows

    private var titleRow: some View {
        HStack(spacing: Theme.s2) {
            Text(job.name).font(Theme.fontJob).lineLimit(1).truncationMode(.middle)
            stateTag
            if job.report?.isVFR == true && !finished { Tag(text: "VFR", style: .warn) }
            Spacer(minLength: 0)
            actions.opacity(hover || selected ? 1 : 0).animation(.easeOut(duration: 0.15), value: hover || selected)
        }
    }

    @ViewBuilder private var stateTag: some View {
        switch job.state {
        case .queued: Tag(text: "Waiting for probe")
        case .probing: Tag(text: "Probing", spinner: true)
        case .waiting:
            if job.needsFix { Tag(text: "Fix settings", style: .down, icon: "exclamationmark.triangle") }
            else { Tag(text: "Waiting") }
        case .running: Tag(text: "Encoding", style: .acc, spinner: true)
        case .done: Tag(text: "Done", style: .live, icon: "checkmark")
        case .failed: Tag(text: "Failed", style: .down, icon: "exclamationmark.triangle")
        case .refused: Tag(text: "Refused", style: .down)
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 6) {
            switch job.state {
            case .running:
                // The engine has no pause: Cancel only.
                IconButton(symbol: "xmark", kind: .row, danger: true, help: "Cancel") { model.cancel(job) }
            case .queued, .probing, .waiting, .refused:
                IconButton(symbol: "xmark", kind: .row, danger: true, help: "Remove") { model.remove(job) }
            case .failed:
                IconButton(symbol: "doc.text.magnifyingglass", kind: .row, help: "Diagnostics") { model.openDiagnostics(job) }
                IconButton(symbol: "arrow.clockwise", kind: .row, help: "Retry") { model.requeue(job) }
                IconButton(symbol: "xmark", kind: .row, danger: true, help: "Remove") { model.remove(job) }
            case .done:
                IconButton(symbol: "doc.text.magnifyingglass", kind: .row, help: "Diagnostics") { model.openDiagnostics(job) }
                IconButton(symbol: "arrow.up.right.square", kind: .row, help: "Show in Finder") { model.showInFinder(job) }
                IconButton(symbol: "arrow.clockwise", kind: .row, help: "Encode again") { model.requeue(job) }
                IconButton(symbol: "xmark", kind: .row, danger: true, help: "Remove") { model.remove(job) }
            }
        }
    }

    private var flowRow: some View {
        HStack(spacing: Theme.s2) {
            if let r = job.report { SpecPill(text: sourceSpec(r)) }
            else { SpecPill(text: "reading…") }
            if job.state != .refused {
                Image(systemName: "arrow.right").font(Theme.icon(Theme.iconS)).foregroundStyle(Theme.faint)
                if job.settings.copyVideo {
                    SpecPill(bold: "Copy video", rest: job.settings.container.label)
                } else {
                    SpecPill(bold: job.presetLabel, rest: outputRest)
                }
            }
        }
    }

    private func sourceSpec(_ r: ProbeReport) -> String {
        var parts = [r.videoCodecName, "\(r.width)×\(r.height)"]
        if let fps = r.fps { parts.append("\(Fmt.fps(fps))p" + (r.isVFR ? " VFR" : "")) }
        if r.transfer != nil, !r.supported { parts.append(r.transfer!.contains("2100") ? "HLG" : (r.transfer!.contains("2084") ? "PQ" : "")) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var outputRest: String {
        var rest = job.isModified ? job.outputSizeLabel + " · custom" : job.outputSizeLabel
        if job.state == .done, let f = job.settings.conformFPS { rest += " · \(FrameRates.label(f))p" }
        return rest
    }

    private var progressRow: some View {
        HStack(spacing: Theme.s2) {
            QMEProgressBar(fraction: job.progress)
            Text("\(Int((job.progress * 100).rounded()))%").font(Theme.mono).foregroundStyle(Theme.muted)
                .frame(width: Theme.pctW, alignment: .trailing)
        }
    }

    /// The source had no colour tags: the engine tags the output on purpose (BT.709 HD, BT.601 SD, per the probe).
    static func assumedTag(_ text: String) -> Tag { Tag(text: text, style: .warn, mono: true) }

    private var metaTags: [Tag]? {
        switch job.state {
        case .running:
            var t: [Tag] = []
            if let rt = job.realtime { t.append(Tag(text: Fmt.realtime(rt), mono: true)) }
            if let left = job.secondsLeft { t.append(Tag(text: "\(TimeEstimate.format(left)) left", mono: true)) }
            t.append(Tag(text: job.destinationLabel, mono: true, truncate: true))
            if let w = job.transparencyWarning { t.append(Tag(text: w, style: .warn)) }
            return t
        case .waiting, .probing, .queued:
            // Invalid settings: only the reasons (the queue skips the job until they are fixed).
            if job.needsFix { return job.issues.map { Tag(text: $0.tagText, style: .down, mono: true) } }
            var t: [Tag] = []
            if job.state == .waiting, let e = job.estimatedSeconds(model.speedSamples) {
                t.append(Tag(text: "est. \(TimeEstimate.format(e))", mono: true))
            }
            t += CardFacts.waitingTags(settings: job.settings, trim: job.trim, duration: job.report?.duration)
                .map { Tag(text: $0, mono: true) }
            t.append(Tag(text: job.destinationLabel, mono: true, truncate: true))
            if let text = job.assumedTagText { t.append(Self.assumedTag(text)) }
            if let w = job.transparencyWarning { t.append(Tag(text: w, style: .warn)) }
            return t
        case .done:
            var t: [Tag] = []
            let facts = CardFacts.finishedTags(settings: job.settings, written: job.framesVerified, dropped: job.conformDropped,
                                               duplicated: job.conformDuplicated, videoCopied: job.videoCopied,
                                               measuredBitrateMbps: job.measuredBitrateMbps)
            for (i, text) in facts.enumerated() {
                let verified = text.hasSuffix("frames verified") || text.hasSuffix("frames identical")
                t.append(Tag(text: text, style: verified && i == 0 ? .live : .plain, mono: true))
            }
            if let c = job.effectiveColorSummary { t.append(Tag(text: c, mono: true)) }
            if let text = job.assumedTagText { t.append(Self.assumedTag(text)) }
            if let b = job.outputBytes { t.append(Tag(text: Fmt.bytes(b), mono: true)) }
            if let rt = job.realtime { t.append(Tag(text: Fmt.realtime(rt), mono: true)) }
            if let w = job.transparencyWarning { t.append(Tag(text: w, style: .warn)) }
            return t
        case .failed, .refused: return nil
        }
    }
}

struct SpecPill: View {
    var bold: String? = nil
    var text: String = ""
    var rest: String = ""
    init(text: String) { self.text = text }
    init(bold: String, rest: String) { self.bold = bold; self.rest = rest }

    var body: some View {
        HStack(spacing: 8) {
            if let bold {
                Text(bold).font(Theme.fontXS(.semibold)).foregroundStyle(Theme.text)
                Text("· \(rest)").font(Theme.mono).foregroundStyle(Theme.text)
            } else {
                Text(text).font(Theme.mono).foregroundStyle(Theme.muted)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, Theme.s2)
        .frame(height: Theme.hTag)
        .background(Capsule().fill(bold == nil ? Theme.sunken : Theme.raised))
        .overlay(Capsule().strokeBorder(bold == nil ? Theme.lineSoft : Theme.line, lineWidth: 1))
        .fixedSize()
    }
}

struct ThumbnailView: View {
    let model: AppModel
    let job: Job
    let hover: Bool

    var body: some View {
        ZStack {
            if let img = job.thumbnail {
                Image(nsImage: img).resizable().scaledToFill()
                    .frame(width: Theme.thumbW, height: Theme.thumbH).clipped()
                    .saturation(job.state == .done ? 0.75 : 1)
            } else {
                LinearGradient(colors: [Color(hex: 0x14273f), Color(hex: 0x1d3a5c), Color(hex: 0x2a2035)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            if job.state == .done || job.state == .failed || job.state == .refused { Theme.shade }
        }
        .frame(width: Theme.thumbW, height: Theme.thumbH)
        .overlay(alignment: .bottomTrailing) {
            if let d = job.durationSeconds {
                Text(Fmt.clock(d)).font(Theme.mono).foregroundStyle(Theme.text)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: Theme.radiusSeg).fill(Theme.overlayDark))
                    .padding(8)
            }
        }
        .overlay(alignment: .topLeading) {
            IconButton(symbol: "eye", kind: .thumb, help: "Quick Look") { model.quickLook(job) }
                .padding(8).opacity(hover ? 1 : 0).animation(.easeOut(duration: 0.15), value: hover)
        }
        .overlay(alignment: .bottomLeading) {
            // Marks where on the timeline the thumbnail frame was taken.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.08))
                    Rectangle().fill(Theme.text.opacity(0.6)).frame(width: geo.size.width * Thumbnails.sampleFraction)
                }
            }
            .frame(height: Theme.scrubH)
            .opacity(hover && job.thumbnail != nil ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: hover)
        }
    }
}

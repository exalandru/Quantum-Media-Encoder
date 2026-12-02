import SwiftUI
import QMECore
import QMEAppModel

/// Per-job Diagnostics sheet (contract: the "Diagnostics" view of qme-main.html): title with the file name,
/// status line, pipeline strip, the engine's event log, a hint, `Copy diagnostics` and `Retry`.
struct DiagnosticsView: View {
    let model: AppModel
    let job: Job

    private var stateStyle: TagStyle { job.state == .done ? .live : .down }
    private var events: [PipelineEvent] { job.events }

    var body: some View {
        VStack(spacing: 0) {
            header
            statusBar
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.s3) {
                    pipeline
                    log
                    Hint(Diagnostics.hint(state: job.state))
                }
                .padding(Theme.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            footer
        }
        .frame(width: 960, height: 600)
        .background(Theme.panel)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl))
        .overlay(
            UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl)
                .strokeBorder(Theme.windowBorder, lineWidth: 1).padding(.top, -2)
        )
        .shadow(color: .black.opacity(0.75), radius: 32, y: 24)
    }

    private var header: some View {
        HStack(spacing: Theme.s2) {
            Image(systemName: "doc.text.magnifyingglass").font(Theme.icon(Theme.iconL))
            Text("Diagnostics — \(job.name)").font(Theme.fontLG()).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: Theme.s2)
            Button { model.copyDiagnostics(job) } label: { ButtonLabel(symbol: "doc.on.doc", title: "Copy diagnostics") }
                .buttonStyle(QMEButtonStyle())
            if job.state == .failed {
                Button { model.retryFromDiagnostics(job) } label: { ButtonLabel(symbol: "arrow.clockwise", title: "Retry") }
                    .buttonStyle(QMEButtonStyle(kind: .primary))
            }
        }
        .padding(.horizontal, Theme.s4).padding(.top, Theme.s4).padding(.bottom, Theme.s3)
    }

    private var statusBar: some View {
        let parts = Diagnostics.statusParts(state: job.state, reason: job.reason, events: events)
        return HStack(spacing: Theme.s2) {
            ForEach(parts.indices, id: \.self) { i in
                if i == 0 { Tag(text: parts[i], style: stateStyle, truncate: true) } else { Tag(text: parts[i], mono: true) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s3)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
    }

    private var pipeline: some View {
        HStack(alignment: .top, spacing: Theme.s2) {
            HeaderLabel(text: "Pipeline").frame(width: 110, alignment: .leading).padding(.top, 4)
            FlowLayout(spacing: 6) {
                ForEach(Diagnostics.strip(events: events, state: job.state), id: \.stage) { status in
                    Tag(text: status.text, style: status.state == .failed ? .down : .plain, mono: true)
                        .opacity(status.state == .notReached || status.state == .notUsed ? 0.6 : 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var log: some View {
        VStack(alignment: .leading, spacing: 0) {
            if events.isEmpty {
                Text("No events were recorded for this job.").foregroundStyle(Theme.faint)
            } else {
                ForEach(events.indices, id: \.self) { i in
                    // Time and stage in their own column, so a wrapped message hangs under the message.
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(Diagnostics.logLine(PipelineEvent(date: events[i].date, stage: events[i].stage, message: "")))
                            .fixedSize()
                        Text(events[i].message)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(events[i].message.hasPrefix("Failed:") ? Theme.down : Theme.muted)
                }
            }
        }
        .font(Theme.mono).lineSpacing(5)
        .textSelection(.enabled)
        .padding(Theme.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(Theme.sunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.lineSoft, lineWidth: 1))
    }

    private var footer: some View {
        HStack(spacing: Theme.s2) {
            Text("Diagnostics is per-job · engine event log of the last run")
                .font(Theme.fontXS()).foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Done") { model.closeDiagnostics() }
                .buttonStyle(QMEButtonStyle(kind: .primary))
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

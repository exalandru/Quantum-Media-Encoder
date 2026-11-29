import SwiftUI
import QMEAppModel

struct QueueView: View {
    @Bindable var model: AppModel
    @State private var hot = false

    private func group(_ states: [JobState]) -> [Job] { model.visibleJobs.filter { states.contains($0.state) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(spacing: Theme.s3) {
                    let r = group([.running]), w = group([.waiting, .probing, .queued]), f = group([.done, .failed, .refused])
                    section("Running", r, showCount: false, first: true)
                    section("Waiting", w, showCount: true, first: r.isEmpty)
                    section("Finished", f, showCount: false, first: r.isEmpty && w.isEmpty)
                    addRow
                }
                .padding(.horizontal, Theme.s5)
                .padding(.top, Theme.s2).padding(.bottom, Theme.s5)
            }
            .scrollIndicators(.automatic)
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusXl).strokeBorder(hot ? Theme.accent : .clear, lineWidth: 2).padding(Theme.s1))
        .onDrop(of: [.fileURL], isTargeted: $hot) { model.handleDrop($0) }
    }

    private var header: some View {
        HStack(spacing: Theme.s2) {
            Text("Queue").font(Theme.fontLG())
            if let s = summary { Tag(text: s, mono: true) }
            Spacer()
            if model.hasFinished {
                Button("Clear Finished") { model.clearFinished() }.buttonStyle(QMEButtonStyle(kind: .ghost))
            }
        }
        .padding(.horizontal, Theme.s5).padding(.top, Theme.s4).padding(.bottom, Theme.s2)
    }

    private var summary: String? {
        var parts: [String] = []
        let r = model.count(.running), w = model.count(.waiting) + model.count(.probing) + model.count(.queued)
        if r > 0 {
            parts.append("\(r) running")
            if let left = model.running?.secondsLeft { parts.append("\(Fmt.left(left)) left") }
        }
        if w > 0 { parts.append("\(w) waiting") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func section(_ title: String, _ jobs: [Job], showCount: Bool, first: Bool) -> some View {
        if !jobs.isEmpty {
            HStack(spacing: Theme.s2) {
                HeaderLabel(text: title)
                if showCount { Tag(text: "\(jobs.count)", mono: true) }
                Spacer()
            }
            .padding(.horizontal, 2).padding(.top, first ? 0 : Theme.s3)
            ForEach(jobs) { JobCard(model: model, job: $0) }
        }
    }

    private var addRow: some View {
        HStack(spacing: Theme.s2) {
            Image(systemName: "plus").font(Theme.icon(Theme.iconL))
            Text("Drop more files or folders").font(Theme.fontSM())
        }
        .foregroundStyle(hot ? Theme.muted : Theme.faint)
        .frame(maxWidth: .infinity).frame(height: Theme.addRowH)
        .background(RoundedRectangle(cornerRadius: Theme.radiusXl).fill(hot ? Theme.accentTint : .clear))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusXl)
            .strokeBorder(hot ? Theme.accentLine : Theme.line, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
        .contentShape(Rectangle())
        .onTapGesture { model.addFilesPanel() }
    }
}

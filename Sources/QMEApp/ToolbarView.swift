import SwiftUI

struct ToolbarView: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: Theme.s2) {
            Color.clear.frame(width: Theme.trafficLightsInset - Theme.s3)
            Text("Quantum Media Encoder")
                .font(Theme.fontSM(.semibold)).foregroundStyle(Theme.muted).lineLimit(1)
                .padding(.trailing, Theme.s3)
            Button { model.addFilesPanel() } label: { ButtonLabel(symbol: "plus", title: "Add Files…") }
                .buttonStyle(QMEButtonStyle())
            if !model.jobs.isEmpty {
                QMESegmented(items: QueueFilter.allCases.map { SegItem(id: $0, label: $0.rawValue, count: model.count($0)) },
                             selected: model.filter) { model.filter = $0 }
            }
            Spacer(minLength: Theme.s2)
            // No watch folders exist yet, so there is no "Watching" tag.
            Tag(text: Hardware.tag, mono: true)
            Rectangle().fill(Theme.line).frame(width: 1, height: Theme.dividerH).padding(.horizontal, Theme.s1)
            if !model.jobs.isEmpty {
                HStack(spacing: 8) {
                    QMESwitch(isOn: model.keepAwake) { model.keepAwake.toggle() }
                    Text("Keep Mac awake").font(Theme.fontSM()).foregroundStyle(Theme.muted)
                }
                .help("Prevents idle sleep while a job is encoding")
                Button { model.toggleQueue() } label: {
                    ButtonLabel(symbol: model.queueRunning ? "pause.fill" : "play.fill",
                                title: model.queueRunning ? "Pause Queue" : "Start Queue")
                }
                .buttonStyle(QMEButtonStyle(kind: .primary))
                .disabled(!model.hasWaiting && !model.queueRunning)
                .help(model.queueRunning ? "Start no new job after the running one" : "Run waiting jobs one at a time, in order")
            }
            IconButton(symbol: "folder.badge.plus", help: "Watch folders — Coming soon", enabled: false) {}
            IconButton(symbol: "gearshape", help: "Preset manager") { model.presetManagerOpen = true }
            if !model.jobs.isEmpty {
                IconButton(symbol: "sidebar.right", on: model.inspectorOpen, help: "Inspector") { model.inspectorOpen.toggle() }
            }
        }
        .padding(.horizontal, Theme.s3)
        .frame(height: Theme.toolbarH)
        .background(Theme.panel)
        .background(WindowDragArea())
    }
}

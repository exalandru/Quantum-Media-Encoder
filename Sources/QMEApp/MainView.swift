import SwiftUI
import AppKit
import QMEAppModel
import QuantumUpdates

struct MainView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ToolbarView(model: model)
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 0) {
                Group {
                    if model.jobs.isEmpty { EmptyStateView(model: model) } else { QueueView(model: model) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if model.showInspector {
                    Rectangle().fill(Theme.line).frame(width: 1)
                    InspectorView(model: model).frame(width: Theme.inspectorW)
                }
            }
            StatusBarView(model: model)
        }
        .background(Theme.bg)
        .onAppear { model.updates.start() }
        // Mockup: the window behind the sheet stays legible, lightly blurred (CSS blur 3px).
        .blur(radius: model.importSheet == nil && !model.presetManagerOpen && model.diagnosticsJob == nil ? 0 : Theme.sheetBackdropBlur)
        .ignoresSafeArea()
        .overlay { importOverlay }
        .overlay { presetManagerOverlay }
        .overlay { diagnosticsOverlay }
    }

    /// The sheet hangs under the toolbar; the window behind it is dimmed and blurred and cannot be clicked.
    @ViewBuilder private var importOverlay: some View {
        if let sheet = model.importSheet {
            ZStack(alignment: .top) {
                Rectangle().fill(Theme.sheetBackdrop).contentShape(Rectangle()).onTapGesture {}
                ImportSheetView(sheet: sheet, presets: model.presets.all, onCancel: { model.cancelImportSheet() }, onImport: { model.confirmImportSheet() })
                    .padding(.top, Theme.toolbarH)
            }
            .ignoresSafeArea()
            .transition(.opacity)
        }
    }
}

extension MainView {
    @ViewBuilder var diagnosticsOverlay: some View {
        if let job = model.diagnosticsJob {
            ZStack(alignment: .top) {
                Rectangle().fill(Theme.sheetBackdrop).contentShape(Rectangle()).onTapGesture {}
                DiagnosticsView(model: model, job: job)
                    .padding(.top, Theme.toolbarH)
            }
            .ignoresSafeArea()
            .transition(.opacity)
        }
    }

    @ViewBuilder var presetManagerOverlay: some View {
        if model.presetManagerOpen {
            ZStack(alignment: .top) {
                Rectangle().fill(Theme.sheetBackdrop).contentShape(Rectangle()).onTapGesture {}
                PresetManagerView(model: model)
                    .padding(.top, Theme.toolbarH)
            }
            .ignoresSafeArea()
            .transition(.opacity)
        }
    }
}

struct StatusBarView: View {
    let model: AppModel
    private var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }
    var body: some View {
        HStack(spacing: Theme.s2) {
            Text(summary)
            Spacer()
            if let update = model.updates.available { UpdateNotice(notifier: model.updates, update: update) }
            Text("QME \(version)")
        }
        .font(Theme.fontXS())
        .foregroundStyle(Theme.faint)
        .padding(.horizontal, Theme.s3)
        .frame(height: Theme.statusH)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
    private var summary: String {
        if model.jobs.isEmpty { return "Ready · no jobs" }
        var parts = ["\(model.jobs.count) job\(model.jobs.count == 1 ? "" : "s")"]
        for (state, word) in [(JobState.running, "running"), (.waiting, "waiting"), (.probing, "probing"), (.queued, "queued for probe"),
                              (.done, "done"), (.failed, "failed"), (.refused, "refused")] {
            let n = model.count(state)
            if n > 0 { parts.append("\(n) \(word)") }
        }
        return parts.joined(separator: " · ")
    }
}

/// "Update available": one small accent item in the status bar, no window. Click opens Quantum Portal when installed, else the
/// app's download page; right-click hides this release's notice.
struct UpdateNotice: View {
    let notifier: UpdateNotifier
    let update: AvailableUpdate

    var body: some View {
        Button {
            switch notifier.destination {
            case .portal:
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: QuantumPortal.bundleId) {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
            case .downloadPage(let url): NSWorkspace.shared.open(url)
            }
        } label: {
            HStack(spacing: Theme.s1) {
                Image(systemName: "arrow.down.circle").font(.system(size: 11))
                Text("Update available · \(update.version)")
            }
            .foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain)
        .help("Quantum Media Encoder \(update.version) is available. Opens \(notifier.destination == .portal ? "Quantum Portal" : "the download page").")
        .contextMenu { Button("Hide this notice") { notifier.dismiss() } }
        .fixedSize().layoutPriority(2)   // never the part that gets truncated
        .accessibilityIdentifier("status.update")
    }
}

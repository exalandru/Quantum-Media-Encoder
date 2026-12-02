import SwiftUI
import QMEAppModel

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

import SwiftUI
import AppKit

/// Finder "Open With" / `open -a QME.app clip.mov` arrive here as one batch.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            for url in urls { AppModel.shared.openURL(url) }
        }
    }
}

@main
struct QMEApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Quantum Media Encoder", id: "main") {
            MainView(model: model)
                .frame(minWidth: 1180, minHeight: 760)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open…") { model.openFile() }.keyboardShortcut("o")
            }
        }
    }
}


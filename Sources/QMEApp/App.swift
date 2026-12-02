import SwiftUI
import AppKit

/// Finder "Open With" / `open -a "Quantum Media Encoder" clip.mov` arrive as one `odoc` Apple event, possibly before any
/// window exists. SwiftUI's own routing drops cold-launch opens for a `Window` scene, so the delegate
/// claims the event itself and feeds the model directly.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) { register() }
    func applicationDidFinishLaunching(_ notification: Notification) { register() }

    /// Quitting mid-encode must not leave a `.part` behind: cancel the running job, let the engine clean
    /// up, then terminate.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = AppModel.shared
        guard model.isEncoding else { return .terminateNow }
        Task { @MainActor in
            await model.prepareToTerminate()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func register() {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleOpen(_:withReply:)),
                                                     forEventClass: AEEventClass(kCoreEventClass),
                                                     andEventID: AEEventID(kAEOpenDocuments))
    }

    @objc func handleOpen(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let list = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return }
        var urls: [URL] = []
        if list.numberOfItems == 0, let u = Self.url(from: list) { urls = [u] }
        for i in stride(from: 1, through: list.numberOfItems, by: 1) {
            if let item = list.atIndex(i), let u = Self.url(from: item) { urls.append(u) }
        }
        guard !urls.isEmpty else { return }
        Task { @MainActor in AppModel.shared.add(urls) }
    }

    private static func url(from desc: NSAppleEventDescriptor) -> URL? {
        guard let data = desc.coerce(toDescriptorType: DescType(typeFileURL))?.data else { return nil }
        return URL(dataRepresentation: data, relativeTo: nil)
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
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Files…") { model.addFilesPanel() }.keyboardShortcut("o")
                Button("Add Folder…") { model.addFolderPanel() }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }
    }
}

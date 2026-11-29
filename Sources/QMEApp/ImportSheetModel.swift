import SwiftUI
import QMEAppModel

/// State of the open import sheet. One instance exists at a time; a second folder arriving merges into it.
@MainActor
@Observable
final class ImportSheetModel {
    private(set) var folders: [URL]
    private(set) var includeSubfolders = false
    var selection = ImportSelection()
    private(set) var ignored: [IgnoredGroup] = []
    private(set) var scanning = true
    var presetID: String
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    init(folders: [URL], presetID: String) {
        self.folders = ImportSheetModel.unique(folders)
        self.presetID = presetID
        rescan()
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    // MARK: Header

    var title: String {
        folders.count == 1 ? "Import from “\(folders[0].lastPathComponent)”" : "Import from \(folders.count) folders"
    }
    var pathLine: String {
        let base = folders.count == 1 ? folders[0].path : folders.map(\.lastPathComponent).joined(separator: ", ")
        let n = selection.totalCount
        return base + " · " + (scanning && n == 0 ? "scanning…" : "\(n) \(n == 1 ? "movie" : "movies") found")
    }
    var ignoredLine: String {
        let total = ignored.reduce(0) { $0 + $1.count }
        guard total > 0 else { return scanning ? "Scanning…" : "No other files in the folder" }
        let shown = ignored.prefix(3).map { "\($0.count) " + ($0.ext.isEmpty ? "no extension" : ".\($0.ext)") }
        let rest = ignored.count > 3 ? ["+\(ignored.count - 3) more types"] : []
        return "\(total) other file\(total == 1 ? "" : "s") ignored · " + (shown + rest).joined(separator: " · ")
    }
    var importTitle: String {
        let n = selection.checkedCount
        return n == 0 ? "Import" : "Import \(n) File\(n == 1 ? "" : "s")"
    }

    // MARK: Scanning

    func setIncludeSubfolders(_ on: Bool) {
        guard on != includeSubfolders else { return }
        includeSubfolders = on
        rescan()
    }

    /// A folder dropped / opened while the sheet is up: list it together with the others.
    func merge(_ urls: [URL]) {
        let merged = ImportSheetModel.unique(folders + urls)
        guard merged.count != folders.count else { return }
        folders = merged
        rescan()
    }

    private func rescan() {
        scanTask?.cancel()
        scanning = true
        let folders = folders, recursive = includeSubfolders
        scanTask = Task {
            let result = await FolderScan.scan(folders: folders, recursive: recursive,
                                               movieExtensions: FileCollector.movieExtensions)
            guard !Task.isCancelled else { return }
            selection.replaceFiles(result.files)
            ignored = result.ignored
            scanning = false
        }
    }

    func cancelScan() { scanTask?.cancel() }
}

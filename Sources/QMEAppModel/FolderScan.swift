import Foundation
import UniformTypeIdentifiers

/// One movie file found by `FolderScan`. File-system metadata only: nothing here is probed.
public struct ScannedFile: Identifiable, Hashable, Sendable {
    /// The absolute path: stable across rescans, so check state survives them.
    public let id: String
    public let url: URL
    public let name: String
    /// Folder part shown faint before the name: "" for files at the top of a folder, otherwise "Cam B/"
    /// (prefixed with the folder name when several folders are listed together).
    public let subfolder: String
    /// Case-folded extension without the dot ("mov" for both .mov and .MOV).
    public let ext: String
    public let size: Int64
    public let modified: Date?
    /// Lower-cased `subfolder + name`, precomputed for the name filter.
    let searchKey: String

    public init(url: URL, subfolder: String, ext: String, size: Int64, modified: Date?) {
        self.id = url.path
        self.url = url
        self.name = url.lastPathComponent
        self.subfolder = subfolder
        self.ext = ext
        self.size = size
        self.modified = modified
        self.searchKey = (subfolder + url.lastPathComponent).lowercased()
    }
}

/// Non-movie files that were skipped, grouped by case-folded extension ("" = no extension).
public struct IgnoredGroup: Hashable, Sendable {
    public let ext: String
    public let count: Int
}

public struct FolderScanResult: Sendable {
    public var files: [ScannedFile] = []
    /// Most frequent first.
    public var ignored: [IgnoredGroup] = []
    public var ignoredTotal: Int { ignored.reduce(0) { $0 + $1.count } }
    public init() {}
}

public enum FolderScan {
    /// Lists the movie files of `folders`. Non-recursive by default; recursive when asked. Hidden files and
    /// package contents are skipped. A movie is an extension in `movieExtensions` OR a type that conforms to
    /// `.movie`. Runs off the main actor; cancellation returns what was found so far (callers discard it).
    @concurrent
    public static func scan(folders: [URL], recursive: Bool, movieExtensions: Set<String>) async -> FolderScanResult {
        let fm = FileManager.default
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !recursive { options.insert(.skipsSubdirectoryDescendants) }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let prefixWithFolder = folders.count > 1

        var files: [ScannedFile] = []
        var seen = Set<String>()
        var ignored: [String: Int] = [:]
        var movieCache: [String: Bool] = [:]

        for root in folders {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: options) else { continue }
            let rootName = root.lastPathComponent
            while let url = enumerator.nextObject() as? URL {
                if Task.isCancelled { return FolderScanResult() }
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                guard seen.insert(url.path).inserted else { continue }
                let ext = url.pathExtension.lowercased()
                let isMovie: Bool
                if let cached = movieCache[ext] { isMovie = cached } else {
                    let v = movieExtensions.contains(ext) || (UTType(filenameExtension: ext)?.conforms(to: .movie) ?? false)
                    movieCache[ext] = v
                    isMovie = v
                }
                guard isMovie else { ignored[ext, default: 0] += 1; continue }

                // `level` 1 = a direct child of the root; deeper levels add subfolders.
                let dirs = url.deletingLastPathComponent().pathComponents.suffix(max(enumerator.level - 1, 0))
                var prefix = dirs.map { $0 + "/" }.joined()
                if prefixWithFolder { prefix = rootName + "/" + prefix }
                files.append(ScannedFile(url: url, subfolder: prefix, ext: ext,
                                         size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate))
            }
        }

        files.sort {
            if $0.subfolder != $1.subfolder { return $0.subfolder.localizedStandardCompare($1.subfolder) == .orderedAscending }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        var result = FolderScanResult()
        result.files = files
        result.ignored = ignored.map { IgnoredGroup(ext: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.ext < $1.ext }
        return result
    }
}

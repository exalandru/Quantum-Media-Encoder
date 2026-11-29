import Foundation

public enum TriState: Equatable, Sendable { case none, some, all }

/// One type chip: a case-folded extension with `checked/total` over every scanned file (not only the filtered ones).
public struct TypeSummary: Equatable, Identifiable, Sendable {
    public let ext: String
    public let checked: Int
    public let total: Int
    public var id: String { ext }
    public var state: TriState { checked == 0 ? .none : checked == total ? .all : .some }
}

/// Pure selection logic of the import sheet. All files start checked; the model stores the UNchecked ids so a
/// rescan keeps the state of files still present and checks newly found ones.
public struct ImportSelection: Sendable {
    public private(set) var files: [ScannedFile]
    public private(set) var unchecked: Set<String>
    /// Files matching the name filter, in list order.
    public private(set) var visible: [ScannedFile]
    public var filter: String { didSet { if filter != oldValue { refreshVisible() } } }

    public init(files: [ScannedFile] = [], filter: String = "") {
        self.files = files
        self.unchecked = []
        self.visible = []
        self.filter = filter
        refreshVisible()
    }

    private mutating func refreshVisible() {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        visible = q.isEmpty ? files : files.filter { $0.searchKey.contains(q) }
    }

    // MARK: Queries

    public func isChecked(_ id: String) -> Bool { !unchecked.contains(id) }
    public var totalCount: Int { files.count }
    public var checkedCount: Int { files.count - unchecked.count }
    /// What Import will add, in list order. The name filter does not hide checked files from the import.
    public var checkedFiles: [ScannedFile] { files.filter { !unchecked.contains($0.id) } }

    /// Most frequent type first; ties by extension.
    public var types: [TypeSummary] {
        var total: [String: Int] = [:], checked: [String: Int] = [:]
        for f in files {
            total[f.ext, default: 0] += 1
            if !unchecked.contains(f.id) { checked[f.ext, default: 0] += 1 }
        }
        return total.map { TypeSummary(ext: $0.key, checked: checked[$0.key] ?? 0, total: $0.value) }
            .sorted { $0.total != $1.total ? $0.total > $1.total : $0.ext < $1.ext }
    }

    /// Header checkbox over the filtered rows: all / mixed / none. No rows = none.
    public var visibleState: TriState {
        let k = visible.reduce(0) { $0 + (unchecked.contains($1.id) ? 0 : 1) }
        return k == 0 ? .none : k == visible.count ? .all : .some
    }

    // MARK: Mutations

    public mutating func toggle(_ id: String) {
        if unchecked.contains(id) { unchecked.remove(id) } else { unchecked.insert(id) }
    }

    /// Click on a chip: if every file of the type is checked, uncheck them all; otherwise check them all.
    public mutating func toggleType(_ ext: String) {
        let ofType = files.filter { $0.ext == ext }
        guard !ofType.isEmpty else { return }
        if ofType.allSatisfy({ !unchecked.contains($0.id) }) {
            unchecked.formUnion(ofType.map(\.id))
        } else {
            unchecked.subtract(ofType.map(\.id))
        }
    }

    /// "only": keep exactly this type checked.
    public mutating func only(_ ext: String) {
        unchecked = Set(files.lazy.filter { $0.ext != ext }.map(\.id))
    }

    public mutating func selectAllVisible() { unchecked.subtract(visible.map(\.id)) }
    public mutating func selectNoneVisible() { unchecked.formUnion(visible.map(\.id)) }

    /// Header checkbox: everything visible checked -> uncheck it; otherwise check it. No rows: nothing happens.
    public mutating func toggleVisible() {
        guard !visible.isEmpty else { return }
        if visibleState == .all { selectNoneVisible() } else { selectAllVisible() }
    }

    /// Rescan result: files still present keep their state, new files arrive checked, vanished ids are forgotten.
    public mutating func replaceFiles(_ new: [ScannedFile]) {
        let present = Set(new.map(\.id))
        unchecked.formIntersection(present)
        files = new
        refreshVisible()
    }
}

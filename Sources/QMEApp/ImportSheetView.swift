import SwiftUI
import AppKit
import QMEAppModel

// MARK: - Small controls

/// Tri-state checkbox: 16 px, radius 4, 1.5 px faint border; checked and mixed fill with the accent.
struct CheckBox: View {
    let state: TriState
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(state == .none ? Color.clear : Theme.accent)
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(state == .none ? Theme.faint : Theme.accent, lineWidth: 1.5)
            switch state {
            case .all: Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundStyle(Theme.onAccent)
            case .some: RoundedRectangle(cornerRadius: 1).fill(Theme.onAccent).frame(width: 8, height: 2)
            case .none: EmptyView()
            }
        }
        .frame(width: 16, height: 16)
    }
}

/// 34 × 20 switch from the mockup (`.sw`).
struct QMESwitch: View {
    let isOn: Bool
    let toggle: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: toggle) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Theme.accentLine : (hover ? Theme.raised : Theme.line))
                Circle().fill(isOn ? Color.white : Theme.muted).frame(width: 14, height: 14).padding(3)
            }
            .frame(width: 34, height: 20)
            .animation(.easeOut(duration: 0.15), value: isOn)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hover = inside
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .onDisappear { if hover { NSCursor.pop(); hover = false } }
    }
}

// MARK: - Sheet

private enum Col {
    static let box: CGFloat = 28, type: CGFloat = 64, size: CGFloat = 90, modified: CGFloat = 130
    static let headH: CGFloat = 34, rowH: CGFloat = 36
}

struct ImportSheetView: View {
    @Bindable var sheet: ImportSheetModel
    let presets: [Preset]
    let onCancel: () -> Void
    let onImport: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            bar
            list
            footer
        }
        .frame(width: 820, height: 700)
        .background(Theme.panel)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl))
        .overlay(
            UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl)
                .strokeBorder(Theme.windowBorder, lineWidth: 1)
                .padding(.top, -2)   // the top edge sits under the toolbar: no top border (mockup: border-top 0)
        )
        .shadow(color: .black.opacity(0.75), radius: 32, y: 24)
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.s2) {
                Image(systemName: "folder.badge.plus").font(Theme.icon(Theme.iconL))
                Text(sheet.title).font(Theme.fontLG()).lineLimit(1).truncationMode(.middle)
            }
            Text(sheet.pathLine).font(Theme.mono).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.s4).padding(.top, Theme.s4).padding(.bottom, Theme.s3)
    }

    // MARK: Type chips + filter row

    private var bar: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            HStack(alignment: .top, spacing: Theme.s2) {
                HeaderLabel(text: "Types").frame(height: Theme.hL).padding(.trailing, 4)
                FlowLayout(spacing: Theme.s2) {
                    ForEach(sheet.selection.types) { t in typeChip(t) }
                }
            }
            HStack(spacing: Theme.s2) {
                searchField
                HStack(spacing: 8) {
                    QMESwitch(isOn: sheet.includeSubfolders) { sheet.setIncludeSubfolders(!sheet.includeSubfolders) }
                    Text("Include subfolders").font(Theme.fontSM()).foregroundStyle(Theme.muted)
                }
                .contentShape(Rectangle())
                .onTapGesture { sheet.setIncludeSubfolders(!sheet.includeSubfolders) }
                Spacer(minLength: 0)
                Button("Select All") { sheet.selection.selectAllVisible() }.buttonStyle(QMEButtonStyle(kind: .ghost))
                Button("Select None") { sheet.selection.selectNoneVisible() }.buttonStyle(QMEButtonStyle(kind: .ghost))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s3)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
    }

    private func typeChip(_ t: TypeSummary) -> some View {
        let all = t.state == .all, some = t.state == .some
        return HStack(spacing: 8) {
            CheckBox(state: t.state)
            Text(".\(t.ext)").font(Theme.fontSM()).foregroundStyle(all ? Theme.accent : some ? Theme.text : Theme.muted)
            Text("\(t.checked)/\(t.total)").font(Theme.mono).foregroundStyle(all ? Theme.accent : Theme.faint)
            Text("only").font(Theme.fontXS()).foregroundStyle(Theme.faint)
                .padding(.leading, 8)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.line).frame(width: 1) }
                .padding(.leading, 2)
                .contentShape(Rectangle())
                .onTapGesture { sheet.selection.only(t.ext) }
        }
        .padding(.leading, 10).padding(.trailing, 12)
        .frame(height: Theme.hL)
        .background(Capsule().fill(all ? Theme.accentTint : Theme.sunken))
        .overlay(Capsule().strokeBorder(all || some ? Theme.accentLine : Theme.line, lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture { sheet.selection.toggleType(t.ext) }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(Theme.icon(Theme.iconS)).foregroundStyle(Theme.faint)
            TextField("Filter by name", text: $sheet.selection.filter)
                .textFieldStyle(.plain).font(Theme.fontSM()).foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 10)
        .frame(width: 240, height: Theme.hL)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
    }

    // MARK: List (lazy: only the visible rows are built)

    private var list: some View {
        // The header is a pinned section header, so it shares the rows' width (the scroller narrows both).
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(sheet.selection.visible) { f in
                        ImportRow(file: f, checked: sheet.selection.isChecked(f.id)) { sheet.selection.toggle(f.id) }
                    }
                } header: {
                    listHeader
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var listHeader: some View {
        HStack(spacing: Theme.s2) {
            CheckBox(state: sheet.selection.visibleState)
                .frame(width: Col.box, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { sheet.selection.toggleVisible() }
            colTitle("Name").frame(maxWidth: .infinity, alignment: .leading)
            colTitle("Type").frame(width: Col.type, alignment: .leading)
            colTitle("Size").frame(width: Col.size, alignment: .trailing)
            colTitle("Modified").frame(width: Col.modified, alignment: .trailing)
        }
        .padding(.horizontal, Theme.s4)
        .frame(height: Col.headH)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
    }

    private func colTitle(_ s: String) -> some View {
        Text(s.uppercased()).font(.system(size: 12, weight: .semibold)).tracking(0.96).foregroundStyle(Theme.faint).lineLimit(1)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: Theme.s2) {
            Text(sheet.ignoredLine).font(Theme.fontXS()).foregroundStyle(Theme.faint)
                .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            QMEPicker(options: presets.map { (id: $0.id, label: $0.name) }, selected: sheet.presetID) { sheet.presetID = $0 }
                .frame(width: 230)
            Button("Cancel", action: onCancel)
                .buttonStyle(QMEButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button(sheet.importTitle, action: onImport)
                .buttonStyle(QMEButtonStyle(kind: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(sheet.selection.checkedCount == 0)
        }
        .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

// MARK: - Row

private struct ImportRow: View {
    let file: ScannedFile
    let checked: Bool
    let toggle: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: Theme.s2) {
            CheckBox(state: checked ? .all : .none).frame(width: Col.box, alignment: .leading)
            (Text(file.subfolder).foregroundStyle(Theme.faint) + Text(file.name))
                .font(Theme.fontSM()).foregroundStyle(checked ? Theme.text : Theme.faint)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Tag(text: file.ext, mono: true).frame(width: Col.type, alignment: .leading)
            Text(Self.size(file.size)).font(Theme.mono).foregroundStyle(checked ? Theme.muted : Theme.faint)
                .frame(width: Col.size, alignment: .trailing)
            Text(Self.date(file.modified)).font(Theme.mono).foregroundStyle(checked ? Theme.muted : Theme.faint)
                .frame(width: Col.modified, alignment: .trailing)
        }
        .padding(.horizontal, Theme.s4)
        .frame(height: Col.rowH)
        .background(hover ? Theme.raised : Color.clear)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: toggle)
    }

    /// "1.2 GB" / "600 MB": decimal units, always a dot (the UI is English whatever the system locale).
    private static func size(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(bytes), i = 0
        while v >= 1000, i < units.count - 1 { v /= 1000; i += 1 }
        let digits = i >= 3 ? 1 : 0
        return String(format: "%.\(digits)f %@", locale: Locale(identifier: "en_US_POSIX"), v, units[i])
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d · H:mm"
        return f
    }()
    private static func date(_ d: Date?) -> String { d.map { formatter.string(from: $0) } ?? "—" }
}

import SwiftUI
import QMEAppModel

/// Preset manager sheet (contract: the "Preset manager" chip of qme-main.html, v2 sizes and SF Symbols).
struct PresetManagerView: View {
    let model: AppModel
    @State private var filter: Filter = .all
    @State private var query = ""

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", prores = "ProRes", avc = "H.264 / HEVC", user = "User"
        var id: String { rawValue }
    }

    private enum Col {
        static let name: CGFloat = 250, container: CGFloat = 150, since: CGFloat = 70, acts: CGFloat = 96
        static let headH: CGFloat = 34, rowH: CGFloat = 40, groupH: CGFloat = 30
    }

    private func matches(_ p: Preset) -> Bool {
        switch filter {
        case .all: break
        case .prores: if !p.settings.codec.isProRes { return false }
        case .avc: if p.settings.codec.isProRes { return false }
        case .user: if p.isBuiltIn { return false }
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || p.name.localizedCaseInsensitiveContains(q)
    }

    private var builtIn: [Preset] { Preset.builtIn.filter(matches) }
    private var user: [Preset] { model.presets.user.filter(matches) }

    var body: some View {
        VStack(spacing: 0) {
            header
            bar
            list
            footer
        }
        .frame(width: 960, height: 640)
        .background(Theme.panel)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl))
        .overlay(
            UnevenRoundedRectangle(bottomLeadingRadius: Theme.radiusXl, bottomTrailingRadius: Theme.radiusXl)
                .strokeBorder(Theme.windowBorder, lineWidth: 1).padding(.top, -2)
        )
        .shadow(color: .black.opacity(0.75), radius: 32, y: 24)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Theme.s2) {
            Image(systemName: "slider.horizontal.3").font(Theme.icon(Theme.iconL))
            Text("Preset manager").font(Theme.fontLG())
            Spacer(minLength: Theme.s2)
            Button { if let j = model.selectedJobs.first { model.promptSavePreset(from: j) } } label: {
                ButtonLabel(symbol: "plus", title: "New from selection")
            }
            .buttonStyle(QMEButtonStyle())
            .disabled(model.selectedJobs.isEmpty)
            .help("Save the settings of the selected job as a preset")
            Button("Import…") {}.buttonStyle(QMEButtonStyle()).disabled(true).help("Coming soon")
            Button("Export…") {}.buttonStyle(QMEButtonStyle()).disabled(true).help("Coming soon")
        }
        .padding(.horizontal, Theme.s4).padding(.top, Theme.s4).padding(.bottom, Theme.s3)
    }

    private var bar: some View {
        HStack(spacing: Theme.s2) {
            QMESegmented(items: Filter.allCases.map { SegItem(id: $0, label: $0.rawValue) }, selected: filter) { filter = $0 }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(Theme.icon(Theme.iconS)).foregroundStyle(Theme.faint)
                TextField("Search presets", text: $query).textFieldStyle(.plain).font(Theme.fontSM()).foregroundStyle(Theme.text)
            }
            .padding(.horizontal, 10)
            .frame(width: 220, height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
        }
        .padding(.horizontal, Theme.s4).padding(.bottom, Theme.s3)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
    }

    // MARK: List

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    if !builtIn.isEmpty { group("Built-in"); ForEach(builtIn) { row($0) } }
                    if !user.isEmpty { group("User"); ForEach(user) { row($0) } }
                    if builtIn.isEmpty && user.isEmpty {
                        Text(filter == .user && model.presets.user.isEmpty
                             ? "No user presets yet. Select a job, set it up, then use Save as Preset… in the inspector."
                             : "No preset matches.")
                            .font(Theme.fontSM()).foregroundStyle(Theme.faint)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Theme.s4)
                    }
                    Text("Deleting a preset never touches jobs that use it: they keep their settings and show the preset as “(deleted)”.")
                        .font(Theme.fontXS()).foregroundStyle(Theme.faint).lineSpacing(3)
                        .padding(.horizontal, Theme.s4).padding(.top, Theme.s3)
                } header: { columnHeader }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var columnHeader: some View {
        HStack(spacing: Theme.s2) {
            colTitle("Name").frame(width: Col.name, alignment: .leading)
            colTitle("Container").frame(width: Col.container, alignment: .leading)
            colTitle("Spec").frame(maxWidth: .infinity, alignment: .leading)
            colTitle("Since").frame(width: Col.since, alignment: .leading)
            Color.clear.frame(width: Col.acts)
        }
        .padding(.horizontal, Theme.s4)
        .frame(height: Col.headH)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
    }

    private func colTitle(_ s: String) -> some View {
        Text(s.uppercased()).font(.system(size: 12, weight: .semibold)).tracking(0.96).foregroundStyle(Theme.faint).lineLimit(1)
    }

    private func group(_ title: String) -> some View {
        HStack { HeaderLabel(text: title); Spacer() }
            .padding(.horizontal, Theme.s4)
            .frame(height: Col.groupH)
            .background(Theme.sunken)
    }

    private func row(_ p: Preset) -> some View {
        PresetRow(preset: p, model: model)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: Theme.s2) {
            Text("\(model.presets.all.count) presets · \(model.presets.user.count) user")
                .font(Theme.fontXS()).foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Done") { model.presetManagerOpen = false }
                .buttonStyle(QMEButtonStyle(kind: .primary))
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private struct PresetRow: View {
        let preset: Preset
        let model: AppModel
        @State private var hover = false

        private static let date: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "MMM d"
            return f
        }()

        private var spec: String {
            let s = preset.settings
            let size = GeometryRules.label(s.geometry, sourceWidth: nil, sourceHeight: nil)
            let tags = s.colorTags.hasAny ? "tags declared" : "tags from source"
            return "\(size) · \(tags) · audio \(s.audio == .passthrough ? "copy" : "none")"
        }

        var body: some View {
            HStack(spacing: Theme.s2) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 2).fill(preset.accent).frame(width: Theme.presetBarH, height: 18)
                    Text(preset.name).font(Theme.fontSM(.semibold)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.tail)
                }
                .frame(width: Col.name, alignment: .leading)
                Text("\(preset.settings.container.label) · \(preset.settings.codec.streamFact)")
                    .font(Theme.mono).foregroundStyle(Theme.muted).lineLimit(1)
                    .frame(width: Col.container, alignment: .leading)
                Text(spec).font(Theme.mono).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(preset.isBuiltIn ? "v1.0" : (preset.createdAt.map { Self.date.string(from: $0) } ?? "—"))
                    .font(Theme.mono).foregroundStyle(Theme.muted)
                    .frame(width: Col.since, alignment: .leading)
                HStack(spacing: 6) {
                    IconButton(symbol: "plus.square.on.square", kind: .row, help: "Duplicate") { model.duplicatePreset(preset.id) }
                    if !preset.isBuiltIn {
                        IconButton(symbol: "pencil", kind: .row, help: "Rename") { model.promptRenamePreset(preset) }
                        IconButton(symbol: "trash", kind: .row, danger: true, help: "Delete") { model.promptDeletePreset(preset) }
                    }
                }
                .frame(width: Col.acts, alignment: .trailing)
                .opacity(hover ? 1 : 0.55)
            }
            .padding(.horizontal, Theme.s4)
            .frame(height: Col.rowH)
            .background(hover ? Theme.raised : Color.clear)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.lineSoft).frame(height: 1) }
            .onHover { hover = $0 }
        }
    }
}

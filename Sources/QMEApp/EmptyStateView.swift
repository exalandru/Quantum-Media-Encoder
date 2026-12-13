import SwiftUI
import QMEAppModel

struct EmptyStateView: View {
    @Bindable var model: AppModel
    @State private var hot = false

    var body: some View {
        VStack(spacing: Theme.s4) {
            StoreNoticeLines(notices: model.storeNotices)
            dropZone
            presetPick
            Text("Output goes next to each source as **name – codec.ext** · the original is never touched")
                .font(Theme.fontXS()).foregroundStyle(Theme.faint)
        }
        .padding(Theme.s5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [.fileURL], isTargeted: $hot) { model.handleDrop($0) }
    }

    private var dropZone: some View {
        VStack(spacing: Theme.s3) {
            Image(systemName: "film")
                .font(Theme.icon(Theme.glyphIcon))
                .foregroundStyle(Theme.accent)
                .frame(width: Theme.glyphBox, height: Theme.glyphBox)
                .background(RoundedRectangle(cornerRadius: Theme.radiusXl).fill(Theme.raised))
                .shadow(color: .black.opacity(0.6), radius: 12, y: 8)
            Text("Drop videos to encode").font(Theme.fontBig).tracking(-0.2)
            Text("Files or whole folders · MOV · MP4 · M4V — anything macOS can decode.\nEach file is probed, then queued with the preset below.")
                .font(Theme.fontMD()).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            HStack(spacing: Theme.s2) {
                Button { model.addFilesPanel() } label: { ButtonLabel(symbol: "plus", title: "Add Files…") }
                    .buttonStyle(QMEButtonStyle(kind: .primary))
                Button { model.addFolderPanel() } label: { ButtonLabel(symbol: "folder.badge.plus", title: "Add Folder…") }
                    .buttonStyle(QMEButtonStyle())
            }
            .padding(.top, Theme.s1)
        }
        .padding(.top, 56).padding(.bottom, 44).padding(.horizontal, Theme.s5)
        .frame(maxWidth: Theme.dropW)
        .background(
            RoundedRectangle(cornerRadius: Theme.radiusDrop)
                .fill(hot ? AnyShapeStyle(Theme.accentTint)
                          : AnyShapeStyle(RadialGradient(colors: [Theme.accent.opacity(0.07), .clear],
                                                         center: .top, startRadius: 0, endRadius: 330)))
        )
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusDrop)
            .strokeBorder(hot ? Theme.accent : Theme.line, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
    }

    private var presetPick: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            HeaderLabel(text: "Preset for new files")
            HStack(spacing: Theme.s2) {
                ForEach(Preset.emptyStateChoices) { p in
                    let on = p.id == model.newFilesPresetID
                    Button { model.newFilesPresetID = p.id } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Capsule().fill(p.accent).frame(width: Theme.presetBarW, height: Theme.presetBarH)
                            Text(p.name).font(Theme.fontSM(.semibold)).foregroundStyle(Theme.text).lineLimit(2).multilineTextAlignment(.leading)
                            Text(p.subtitle).font(Theme.mono).foregroundStyle(Theme.muted).lineLimit(2).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(on ? Theme.accentTint : Theme.panel))
                        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg)
                            .strokeBorder(on ? Theme.accentLine : Theme.lineSoft, lineWidth: on ? 2 : 1))
                        .contentShape(RoundedRectangle(cornerRadius: Theme.radiusLg))
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: Theme.dropW)
    }
}

/// The saved queue / presets that this version could not give back: one plain line each, where the queue shows its empty state
/// (and above the list when only some entries were unreadable).
struct StoreNoticeLines: View {
    let notices: [String]
    var body: some View {
        ForEach(notices, id: \.self) { text in
            Text(text).font(Theme.fontSM()).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
        }
    }
}

import SwiftUI
import AppKit
import QMECore

struct MainView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            HStack(spacing: Theme.s3) {
                Spacer().frame(width: 68)
                Text("Quantum Media Encoder")
                    .font(Theme.fontSM(.semibold))
                    .foregroundStyle(Theme.muted)
                Spacer()
                Button("Open…") { model.openFile() }
                    .buttonStyle(QMEButtonStyle(kind: .primary))
            }
            .padding(.horizontal, Theme.s3)
            .frame(height: 46)
            .background(Theme.panel)

            // Body
            HStack(alignment: .top, spacing: 0) {
                // Queue / file area
                VStack(alignment: .leading, spacing: Theme.s3) {
                    HeaderLabel(text: "Source")

                    if let url = model.sourceURL {
                        fileCard(url)
                        if let report = model.report {
                            probeCard(report)
                        }
                    } else {
                        emptyState
                    }

                    Spacer()
                }
                .padding(Theme.s4)
                .frame(maxWidth: .infinity, alignment: .topLeading)

                // Inspector
                VStack(alignment: .leading, spacing: Theme.s3) {
                    HeaderLabel(text: "Recipe")
                    codecPicker
                    containerPicker
                    convertButton
                    statusArea
                    Spacer()
                }
                .padding(Theme.s4)
                .frame(width: 372)
                .background(Theme.panel)
                .overlay(Rectangle().fill(Theme.line).frame(width: 1).frame(maxWidth: 1, alignment: .leading))
            }

            // Status bar
            HStack {
                if let result = model.resultMessage {
                    Text(result).font(Theme.mono).foregroundStyle(Theme.live)
                } else if let error = model.errorMessage {
                    Text(error).font(Theme.mono).foregroundStyle(Theme.down)
                } else {
                    Text("Ready").font(Theme.mono).foregroundStyle(Theme.faint)
                }
                Spacer()
                Text("QME 1.0.0").font(Theme.mono).foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, Theme.s3)
            .frame(height: 34)
            .background(Theme.panel)
            .overlay(Rectangle().fill(Theme.line).frame(height: 1).frame(maxHeight: 1, alignment: .top))
        }
        .background(Theme.bg)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in model.openURL(url) }
            }
            return true
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.s2) {
            Image(systemName: "film")
                .font(.system(size: 48))
                .foregroundStyle(Theme.faint)
            Text("Drop a media file here")
                .font(Theme.fontMD(.semibold))
                .foregroundStyle(Theme.muted)
            Text("or use Open…")
                .font(Theme.fontSM())
                .foregroundStyle(Theme.faint)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.s5)
        .background(Theme.sunken)
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [6])))
    }

    private func fileCard(_ url: URL) -> some View {
        HStack(spacing: Theme.s3) {
            RoundedRectangle(cornerRadius: Theme.radiusLg)
                .fill(Theme.raised)
                .frame(width: 96, height: 54)
                .overlay(Image(systemName: "play.rectangle.fill").font(.system(size: 28)).foregroundStyle(Theme.accent))
            VStack(alignment: .leading, spacing: 4) {
                Text(url.lastPathComponent)
                    .font(Theme.fontMD(.semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(url.path)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.faint)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(Theme.s3)
        .background(Theme.panel)
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusXl).strokeBorder(Theme.lineSoft, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusXl))
    }

    private func probeCard(_ report: ProbeReport) -> some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            HeaderLabel(text: "Probe")
            HStack(spacing: Theme.s2) {
                Tag(text: report.videoCodecName, style: .acc)
                Tag(text: "\(report.width)×\(report.height)", style: .plain, mono: true)
                if let fps = report.fps {
                    Tag(text: String(format: "%.2f fps", fps), style: .plain, mono: true)
                }
                if report.isVFR {
                    Tag(text: "VFR", style: .warn)
                }
            }
            HStack(spacing: Theme.s2) {
                Tag(text: String(format: "%.2f s", report.duration), style: .plain, mono: true)
                if let frameCount = report.frameCount {
                    Tag(text: "\(frameCount) frames", style: .plain, mono: true)
                }
                Tag(text: report.supported ? "supported" : "refused", style: report.supported ? .live : .down)
            }
            if !report.warnings.isEmpty {
                ForEach(report.warnings, id: \.self) { warning in
                    Text(warning)
                        .font(Theme.fontXS())
                        .foregroundStyle(Theme.warn)
                        .lineLimit(2)
                }
            }
        }
        .padding(Theme.s3)
        .background(Theme.panel)
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.lineSoft, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLg))
    }

    private var codecPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HeaderLabel(text: "Codec")
            Picker("Codec", selection: $model.codecIndex) {
                ForEach(AppModel.codecNames.indices, id: \.self) { i in
                    Text(AppModel.codecNames[i]).tag(i)
                }
            }
            .pickerStyle(.menu)
            .tint(Theme.accent)
        }
    }

    private var containerPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HeaderLabel(text: "Container")
            QMESegmentedPill(options: AppModel.containerNames, selected: $model.containerIndex)
        }
    }

    private var convertButton: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            if model.isConverting {
                HStack(spacing: Theme.s2) {
                    Button("Cancel") { model.cancel() }
                        .buttonStyle(QMEButtonStyle(kind: .danger))
                    Text(String(format: "%.0f%%", model.progress * 100))
                        .font(Theme.mono)
                        .foregroundStyle(Theme.muted)
                    Spacer()
                }
                QMEProgressBar(fraction: model.progress)
            } else {
                Button("Convert") { model.convert() }
                    .buttonStyle(QMEButtonStyle(kind: .primary))
                    .frame(maxWidth: .infinity)
                    .disabled(model.sourceURL == nil)
            }
        }
    }

    private var statusArea: some View {
        VStack(alignment: .leading, spacing: Theme.s2) {
            if let path = model.outputPath {
                HeaderLabel(text: "Output")
                Text(path.lastPathComponent)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

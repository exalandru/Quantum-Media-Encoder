import SwiftUI
import CoreVideo
import QMECore

struct InspectorSections: View {
    let model: AppModel
    let job: Job
    let locked: Bool
    @Binding var openRaw: String

    private var open: Set<String> { Set(openRaw.split(separator: ",").map(String.init)) }
    private func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { open.contains(key) },
                set: { on in var s = open; if on { s.insert(key) } else { s.remove(key) }; openRaw = s.sorted().joined(separator: ",") })
    }
    private var s: JobSettings { job.settings }

    var body: some View {
        VStack(spacing: Theme.s3) {
            SectionBox(title: "Video", summary: "\(s.codec.label) · \(s.container.label) · \(s.codec.pixelFormatFact)", open: binding("video")) { video }
            SectionBox(title: "Size & crop", summary: "source size", open: binding("size")) { size }
            SectionBox(title: "Colour", summary: colourSummary, open: binding("colour")) { colour }
            SectionBox(title: "Audio", summary: s.audio == .passthrough ? "copy" : "none", open: binding("audio")) { audio }
        }
    }

    // MARK: Video

    private var video: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: Theme.s2) {
                FieldLabel(title: "Codec") {
                    QMEPicker(options: OutputCodec.allCases.map { ($0, $0.label) }, selected: s.codec) { model.setCodec($0) }
                }
                FieldLabel(title: "Container") {
                    QMESegmented(items: OutputContainer.allCases.map { SegItem(id: $0, label: $0.label, enabled: s.codec.isAllowed(in: $0)) },
                                 selected: s.container, full: true) { model.setContainer($0) }
                }
            }
            .disabled(locked).opacity(locked ? 0.5 : 1)
            HStack(spacing: Theme.s2) {
                FieldLabel(title: "Bitrate (Mb/s)") { DisabledField(text: "auto") }
                FieldLabel(title: "Keyframe every") { DisabledField(text: "auto") }
            }
            Hint("Rate control arrives with the next engine phase.")
            Hint("Encoder input: \(s.codec.pixelFormatFact), \(s.codec.candidatePixelFormats.first?.range ?? "video") range — fixed by the codec, not a choice. Checked on this Mac at encode time.")
        }
    }

    private var size: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: Theme.s2) {
                FieldLabel(title: "Width") { DisabledField(text: job.report.map { "\($0.width)" } ?? "—") }
                FieldLabel(title: "Height") { DisabledField(text: job.report.map { "\($0.height)" } ?? "—") }
            }
            Hint("Scaling and crop arrive with the Metal filter phase (E2). Output keeps the source size.")
        }
    }

    // MARK: Colour

    private enum Pri: String, CaseIterable { case source, rec709, p3 }
    private static let rec709P = kCVImageBufferColorPrimaries_ITU_R_709_2 as String
    private static let rec709T = kCVImageBufferTransferFunction_ITU_R_709_2 as String
    private static let rec709M = kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
    private static let p3P = kCVImageBufferColorPrimaries_P3_D65 as String

    private func option(_ v: String?, rec709: String, p3: String? = nil) -> String {
        guard let v else { return "source" }
        if v == rec709 { return "rec709" }
        if let p3, v == p3 { return "p3" }
        return "source"
    }

    private var colour: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: Theme.s2) {
                FieldLabel(title: "Primaries") {
                    QMEPicker(options: [("source", "From source"), ("rec709", "Rec.709"), ("p3", "Display P3")],
                              selected: option(s.colorTags.primaries, rec709: Self.rec709P, p3: Self.p3P)) { id in
                        model.setColor(primaries: .some(id == "rec709" ? Self.rec709P : id == "p3" ? Self.p3P : nil), transfer: nil, matrix: nil)
                    }
                }
                FieldLabel(title: "Transfer") {
                    QMEPicker(options: [("source", "From source"), ("rec709", "Rec.709")],
                              selected: option(s.colorTags.transfer, rec709: Self.rec709T)) { id in
                        model.setColor(primaries: nil, transfer: .some(id == "rec709" ? Self.rec709T : nil), matrix: nil)
                    }
                }
            }
            FieldLabel(title: "Matrix") {
                QMEPicker(options: [("source", "From source"), ("rec709", "Rec.709")],
                          selected: option(s.colorTags.matrix, rec709: Self.rec709M)) { id in
                    model.setColor(primaries: nil, transfer: nil, matrix: .some(id == "rec709" ? Self.rec709M : nil))
                }
            }
            .disabled(locked).opacity(locked ? 0.5 : 1)
            Hint("Tags are written as declared and verified on the finished file. HDR sources are refused in this version.")
        }
        .disabled(locked)
    }

    private var colourSummary: String {
        let t = s.colorTags
        if !t.hasAny { return "from source" + (job.effectiveColorSummary.map { " · \($0)" } ?? "") }
        let tags = [t.primaries.map(Fmt.shortPrimaries), t.transfer == nil ? nil : "transfer", t.matrix == nil ? nil : "matrix"]
        return "declared · " + tags.compactMap { $0 }.joined(separator: " + ")
    }

    // MARK: Audio

    private var audio: some View {
        VStack(alignment: .leading, spacing: 12) {
            QMESegmented(items: [SegItem(id: AudioMode.passthrough, label: "Copy"), SegItem(id: AudioMode.none, label: "None")],
                         selected: s.audio, full: true) { model.setAudio($0) }
                .disabled(locked).opacity(locked ? 0.5 : 1)
            Hint("AAC transcode arrives with the audio phase.")
        }
    }
}

struct Hint: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text).font(Theme.fontXS()).foregroundStyle(Theme.faint).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    }
}

struct SectionBox<Content: View>: View {
    let title: String
    let summary: String
    @Binding var open: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: Theme.s2) {
                    Image(systemName: "chevron.right").font(Theme.icon(Theme.iconS)).foregroundStyle(Theme.faint)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text(title).font(Theme.fontSM(.semibold)).foregroundStyle(Theme.text)
                    Spacer(minLength: Theme.s2)
                    Text(summary).font(Theme.mono).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.tail)
                }
                .padding(.horizontal, Theme.s3)
                .frame(height: Theme.sectionH)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                content.padding(.horizontal, Theme.s3).padding(.top, 2).padding(.bottom, Theme.s3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(Theme.fieldset))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.lineSoft, lineWidth: 1))
    }
}

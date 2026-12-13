import SwiftUI
import CoreVideo
import QMECore
import QMEAppModel

struct InspectorSections: View {
    let model: AppModel
    let job: Job
    /// Every selected editable job (empty when the selection is locked).
    var jobs: [Job] = []
    let locked: Bool
    @Binding var openRaw: String

    private var open: Set<String> { Set(openRaw.split(separator: ",").map(String.init)) }
    private func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { open.contains(key) },
                set: { on in var s = open; if on { s.insert(key) } else { s.remove(key) }; openRaw = s.sorted().joined(separator: ",") })
    }
    private var s: JobSettings { job.settings }
    private var multi: Bool { jobs.count > 1 }

    var body: some View {
        VStack(spacing: Theme.s3) {
            SectionBox(title: "Video", summary: s.copyVideo ? "Copy · \(s.container.label)" : "\(s.codec.label) · \(s.container.label) · \(s.codec.streamFact)",
                       open: binding("video")) { video }
            SectionBox(title: "Trim & frame rate", summary: trimSummary, bad: multi ? false : job.trimIssue != nil,
                       open: binding("trim")) { TrimFrameRateBody(model: model, job: job, jobs: jobs.isEmpty ? [job] : jobs, locked: locked) }
            SectionBox(title: "Size & crop", summary: s.copyVideo ? "locked by Copy" : job.outputSizeLabel,
                       locked: s.copyVideo, open: binding("size")) { size }
            SectionBox(title: "Colour", summary: s.copyVideo ? "locked by Copy" : colourSummary,
                       warn: !s.copyVideo && !job.assumedColorFields.isEmpty, locked: s.copyVideo, open: binding("colour")) { colour }
            SectionBox(title: "Audio", summary: audioSummary, open: binding("audio")) { audio }
        }
    }

    // MARK: Video

    private var video: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: Theme.s2) {
                FieldLabel(title: "Codec") {
                    QMEPicker(options: Self.codecOrder.map { ($0.rawValue, $0.label) } + [(Self.copyID, "Copy video")],
                              selected: s.copyVideo ? Self.copyID : s.codec.rawValue, separatorBefore: [Self.copyID]) { id in
                        if id == Self.copyID { model.setCopyVideo() }
                        else if let c = OutputCodec(rawValue: id) { model.setCodec(c) }
                    }
                }
                FieldLabel(title: "Container") {
                    QMESegmented(items: OutputContainer.allCases.map { SegItem(id: $0, label: $0.label, enabled: s.copyVideo || s.codec.isAllowed(in: $0)) },
                                 selected: s.container, full: true) { model.setContainer($0) }
                }
            }
            .disabled(locked).opacity(locked ? 0.5 : 1)
            if s.copyVideo {
                HStack(spacing: Theme.s2) {
                    FieldLabel(title: "Bitrate (Mb/s)") { DisabledField(text: "copy") }
                    FieldLabel(title: "Keyframe every (s)") { DisabledField(text: "copy") }
                }
                Hint("The source \(job.report?.videoCodecName ?? "video") stream is copied bit for bit: only the container changes. Size, crop, colour, frame rate, bitrate and keyframes stay as the source.")
            } else {
                if s.codec.isProRes {
                    Hint(RateFields.proResHint)
                } else {
                    HStack(spacing: Theme.s2) {
                        FieldLabel(title: "Bitrate (Mb/s)") {
                            RateNumField(placeholder: job.bitratePlaceholder, value: s.bitrateMbps) { model.setBitrate($0) }
                        }
                        FieldLabel(title: "Keyframe every (s)") {
                            RateNumField(placeholder: RateFields.keyframePlaceholder, value: s.keyframeIntervalSeconds) { model.setKeyframeInterval($0) }
                        }
                    }
                    .disabled(locked).opacity(locked ? 0.5 : 1)
                    if let issue = job.issues.first(where: \.isRate), !multi {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle").font(Theme.icon(Theme.iconS, .semibold))
                            Text(issue.message).font(Theme.fontXS()).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(Theme.down)
                    } else {
                        Hint("Leave a field empty for auto: the grey number is what will be written for this job's output size and frame rate.")
                    }
                }
                Hint("Encoder input: \(s.codec.pixelFormatFact), \(s.codec.candidatePixelFormats.first?.range ?? "video") range — fixed by the codec, not a choice. Checked on this Mac at encode time.")
            }
        }
    }

    // MARK: Size & crop

    private var g: GeometrySettings { s.geometry }

    private func numBinding(_ get: @escaping (GeometrySettings) -> Int?, _ set: @escaping (inout GeometrySettings, Int?) -> Void,
                            emptyIsZero: Bool = false) -> Binding<String> {
        Binding(get: { get(g).map(String.init) ?? "" },
                set: { text in
                    let t = text.trimmingCharacters(in: .whitespaces)
                    if t.isEmpty { model.setGeometry { set(&$0, emptyIsZero ? 0 : nil) } }
                    else if let n = Int(t) { model.setGeometry { set(&$0, n) } }
                })
    }

    private var size: some View {
        let srcW = job.report.map { "\($0.width)" } ?? "source"
        let srcH = job.report.map { "\($0.height)" } ?? "source"
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: Theme.s2) {
                    FieldLabel(title: "Width") { NumField(placeholder: srcW, text: numBinding({ $0.width }, { $0.width = $1 })) }
                    FieldLabel(title: "Height") { NumField(placeholder: srcH, text: numBinding({ $0.height }, { $0.height = $1 })) }
                }
                FieldLabel(title: "Fit") {
                    QMESegmented(items: FitMode.allCases.map { SegItem(id: $0, label: $0.rawValue.capitalized) },
                                 selected: g.fit, full: true) { f in model.setGeometry { $0.fit = f } }
                }
                FieldLabel(title: "Crop (left · right · top · bottom)") {
                    HStack(spacing: Theme.s1) {
                        NumField(placeholder: "0", text: numBinding({ $0.cropLeft }, { $0.cropLeft = $1 ?? 0 }, emptyIsZero: true))
                        NumField(placeholder: "0", text: numBinding({ $0.cropRight }, { $0.cropRight = $1 ?? 0 }, emptyIsZero: true))
                        NumField(placeholder: "0", text: numBinding({ $0.cropTop }, { $0.cropTop = $1 ?? 0 }, emptyIsZero: true))
                        NumField(placeholder: "0", text: numBinding({ $0.cropBottom }, { $0.cropBottom = $1 ?? 0 }, emptyIsZero: true))
                    }
                }
            }
            .disabled(locked).opacity(locked ? 0.5 : 1)
            if let problem = job.geometryProblem {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").font(Theme.icon(Theme.iconS, .semibold))
                    Text(problem).font(Theme.fontXS()).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Theme.down)
                Hint("You can still start this job; the engine will refuse it and the reason will show on the card.")
            } else {
                Hint("Empty width or height keeps the cropped source size. Crop is in source pixels (stored frame) and applies before scaling.")
            }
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

    private static let convertHelp = "Converting colour primaries/transfer is not supported in this version"

    private var colour: some View {
        // A field the source declares can only stay "From source"; a missing one may be declared.
        let priLocked = job.report?.primaries != nil
        let trcLocked = job.report?.transfer != nil
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: Theme.s2) {
                FieldLabel(title: "Primaries") {
                    QMEPicker(options: [("source", "From source"), ("rec709", "Rec.709"), ("p3", "Display P3")],
                              selected: option(s.colorTags.primaries, rec709: Self.rec709P, p3: Self.p3P),
                              disabledIDs: priLocked ? ["rec709", "p3"] : [], disabledHelp: Self.convertHelp) { id in
                        model.setColor(primaries: .some(id == "rec709" ? Self.rec709P : id == "p3" ? Self.p3P : nil), transfer: nil, matrix: nil)
                    }
                }
                FieldLabel(title: "Transfer") {
                    QMEPicker(options: [("source", "From source"), ("rec709", "Rec.709")],
                              selected: option(s.colorTags.transfer, rec709: Self.rec709T),
                              disabledIDs: trcLocked ? ["rec709"] : [], disabledHelp: Self.convertHelp) { id in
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
            Hint("Tags are written as declared and verified on the finished file. HDR sources keep their tags; they cannot be re-tagged or tone-mapped in this version.")
        }
        .disabled(locked).opacity(locked ? 0.5 : 1)
    }

    private var colourSummary: String {
        let t = s.colorTags
        if let assumed = AssumedColorText.summary(report: job.report, declared: t) {
            // The engine will ASSUME these fields: never say "from source" for them.
            return assumed
        }
        if !t.hasAny { return "from source" + (job.effectiveColorSummary.map { " · \($0)" } ?? "") }
        let tags = [t.primaries.map(Fmt.shortPrimaries), t.transfer == nil ? nil : "transfer", t.matrix == nil ? nil : "matrix"]
        return "declared · " + tags.compactMap { $0 }.joined(separator: " + ")
    }

    // MARK: Audio

    private var trimSummary: String {
        CardFacts.trimSectionSummary(settings: s, trim: job.trim, duration: job.report?.duration, multi: multi,
                                     invalid: !multi && job.trimIssue != nil)
    }

    private var channels: Int? { job.report?.audioChannels }
    private var tooManyChannels: Bool { jobs.contains { ($0.report?.audioChannels ?? 0) > AACLimits.maxChannels } || (channels ?? 0) > AACLimits.maxChannels }
    private var aacDisabled: Bool { s.copyVideo || tooManyChannels }

    private var audioSummary: String {
        if s.audio == .passthrough, let n = channels, n > AACLimits.maxChannels {
            return "\(n) ch \(Self.audioName(job.report?.audioFormat)) · copy"
        }
        return CardFacts.audioSummary(s.audio, source: job.sourceFacts, sampleRate: job.report?.audioSampleRate)
    }

    static func audioName(_ fourcc: String?) -> String {
        guard let f = fourcc?.trimmingCharacters(in: .whitespaces).lowercased(), !f.isEmpty else { return "audio" }
        switch f {
        case "aac": return "AAC"
        case "lpcm", "sowt", "twos", "in24", "in32", "fl32", "fl64": return "PCM"
        default: return f.uppercased()
        }
    }

    private enum AudioChoice: Hashable { case copy, aac, off }
    private var audioChoice: AudioChoice {
        switch s.audio { case .passthrough: .copy; case .none: .off; case .aac: .aac }
    }
    private var aacBitrate: Int { if case .aac(let b) = s.audio { b } else { AACLimits.defaultBitrate } }

    private var audio: some View {
        VStack(alignment: .leading, spacing: 12) {
            QMESegmented(items: [SegItem(id: AudioChoice.copy, label: "Copy"),
                                 SegItem(id: .aac, label: "AAC", enabled: !aacDisabled),
                                 SegItem(id: .off, label: "None")],
                         selected: audioChoice, full: true) { c in
                switch c {
                case .copy: model.setAudio(.passthrough)
                case .aac: model.setAudio(.aac(bitrate: aacBitrate))
                case .off: model.setAudio(.none)
                }
            }
            .disabled(locked).opacity(locked ? 0.5 : 1)
            if case .aac = s.audio {
                FieldLabel(title: "Bitrate (kb/s per stereo pair)") {
                    QMESegmented(items: AACLimits.bitrates.map { SegItem(id: $0, label: "\($0 / 1000)") },
                                 selected: aacBitrate, full: true) { model.setAudio(.aac(bitrate: $0)) }
                        .disabled(locked).opacity(locked ? 0.5 : 1)
                }
            }
            if let issue = job.issues.first(where: { !$0.isTrim && !$0.isRate }), !multi {
                Text(issue.message).font(Theme.fontXS()).foregroundStyle(Theme.down).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if tooManyChannels, !s.copyVideo {
                Text("AAC keeps up to \(AACLimits.maxChannels) channels, so AAC is unavailable. Copy the PCM (MOV) or drop the audio.")
                    .font(Theme.fontXS()).foregroundStyle(Theme.warn).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            } else {
                Hint(audioHint)
            }
        }
    }

    private var audioHint: String {
        if s.copyVideo { return "A copy never re-encodes, sound included. To transcode the audio, pick a video codec." }
        guard let r = job.report else { return "" }
        guard r.audioFormat != nil || (r.audioChannels ?? 0) > 0 else { return "This source has no audio." }
        let source = "\(Self.audioName(r.audioFormat)) \(CardFacts.layout(channels: r.audioChannels, sampleRate: r.audioSampleRate, forAAC: false))"
        switch s.audio {
        case .passthrough: return "The source audio (\(source)) is copied as it is."
        case .none: return "No audio is written."
        case .aac(let b):
            let out = CardFacts.layout(channels: r.audioChannels, sampleRate: r.audioSampleRate, forAAC: true)
            return "Source \(source) → AAC-LC \(out) at \(b / 1000) kb/s. 5.1 is kept as 5.1 (3 pairs: \(3 * b / 1000) kb/s)"
                + ". 44.1 and 48 kHz are kept; other rates become 48 kHz."
        }
    }

    private static let copyID = "copy-video"
    private static let codecOrder: [OutputCodec] = [.h264, .hevc, .proRes422HQ, .proRes4444, .proRes4444XQ]
}

/// A numeric field for an optional Double: empty = nil (auto). Keeps its own text so "10." survives while typing.
struct RateNumField: View {
    let placeholder: String
    let value: Double?
    let commit: (Double?) -> Void
    @State private var text = ""

    private var asEntry: RateFields.Entry { value.map { .value($0) } ?? .auto }

    var body: some View {
        NumField(placeholder: placeholder, text: $text)
            .onAppear { text = RateFields.text(value) }
            .onChange(of: text) { _, t in
                let entry = RateFields.parse(t)
                if entry != .invalid, entry != asEntry {
                    if case .value(let v) = entry { commit(v) } else { commit(nil) }
                }
            }
            .onChange(of: value) { _, _ in
                if RateFields.parse(text) != asEntry { text = RateFields.text(value) }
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
    /// Summary in the warn style (an assumption the user should see).
    var warn = false
    /// Summary in red (invalid input inside).
    var bad = false
    /// Locked by another choice (Copy video): not openable, title muted.
    var locked = false
    @Binding var open: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Button { if !locked { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } } label: {
                HStack(spacing: Theme.s2) {
                    Image(systemName: "chevron.right").font(Theme.icon(Theme.iconS)).foregroundStyle(Theme.faint)
                        .rotationEffect(.degrees(open && !locked ? 90 : 0))
                    Text(title).font(Theme.fontSM(.semibold)).foregroundStyle(locked ? Theme.muted : Theme.text).lineLimit(1)
                    Spacer(minLength: Theme.s2)
                    if warn {
                        Tag(text: summary, style: .warn, mono: true)
                    } else {
                        Text(summary).font(Theme.mono).foregroundStyle(bad ? Theme.down : Theme.muted).lineLimit(1).truncationMode(.tail)
                    }
                }
                .padding(.horizontal, Theme.s3)
                .frame(height: Theme.sectionH)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open && !locked {
                content.padding(.horizontal, Theme.s3).padding(.top, 2).padding(.bottom, Theme.s3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(RoundedRectangle(cornerRadius: Theme.radiusLg).fill(Theme.fieldset))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusLg).strokeBorder(Theme.lineSoft, lineWidth: 1))
    }
}

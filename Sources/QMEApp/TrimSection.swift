import SwiftUI
import AppKit
import QMECore
import QMEAppModel

/// "Trim & frame rate": filmstrip range bar with In / Out handles, In / Out / Duration fields, "Whole file",
/// frame-rate segmented + picker. Contract: .hermes/mockups/qme-inspector-e3.html.
struct TrimFrameRateBody: View {
    let model: AppModel
    /// The job the controls show.
    let job: Job
    /// Every selected editable job (frame rate applies to all; trim only when there is exactly one).
    let jobs: [Job]
    let locked: Bool

    private var multi: Bool { jobs.count > 1 }
    private var s: JobSettings { job.settings }
    private var duration: Double { job.report?.duration ?? 0 }
    private var fps: Double? { job.gridFPS }
    private var start: Double { job.trim?.start ?? 0 }
    private var end: Double { job.trim?.end ?? duration }
    private var issue: JobIssue? { multi ? nil : job.trimIssue }
    private var readOnly: Bool { locked || multi || job.report == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Trim").font(Theme.fontXS()).foregroundStyle(Theme.muted)
                    Spacer(minLength: 0)
                    if !multi {
                        Button("Whole file") { model.setTrim(nil) }
                            .buttonStyle(QMEButtonStyle(kind: .ghost))
                            .disabled(locked || job.trim == nil)
                    }
                }
                .padding(.bottom, multi ? 6 : 0)
                TrimBar(model: model, job: job, interactive: !readOnly)
            }
            if multi {
                lockLine("Trim is set per file: select a single job to change it. Each job keeps its own.", icon: nil)
            } else {
                HStack(spacing: Theme.s2) {
                    FieldLabel(title: "In") {
                        TimeField(value: { start }, bad: issue == .trimStartNegative || issue == .trimNotBeforeOut, enabled: !readOnly) { v in
                            commit(start: FrameGrid.snapTyped(v, fps: fps, duration: duration), end: end)
                        }
                    }
                    FieldLabel(title: "Out") {
                        TimeField(value: { end }, bad: issue.map { if case .trimOutPastEnd = $0 { true } else { $0 == .trimNotBeforeOut } } ?? false,
                                  enabled: !readOnly) { v in
                            commit(start: start, end: FrameGrid.snapTyped(v, fps: fps, duration: duration))
                        }
                    }
                    FieldLabel(title: "Duration") {
                        TimeField(value: { issue == nil ? end - start : nil }, bad: false, enabled: false) { _ in }
                    }
                }
                .disabled(locked).opacity(locked ? 0.5 : 1)
                if let issue {
                    Text(issue.message).font(Theme.fontXS()).foregroundStyle(Theme.down).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Hint(trimHint)
                }
            }
            FieldLabel(title: "Frame rate") {
                QMESegmented(items: [SegItem(id: false, label: "Same as source"),
                                     SegItem(id: true, label: "Constant", enabled: !s.copyVideo)],
                             selected: s.conformFPS != nil, full: true) { constant in
                    model.setConformFPS(constant ? (s.conformFPS ?? Self.nearestRate(to: fps)) : nil)
                }
                .disabled(locked).opacity(locked ? 0.5 : 1)
            }
            if s.copyVideo {
                lockLine("Changing the frame rate needs a re-encode: pick a codec.", icon: "exclamationmark.triangle")
            } else if let f = s.conformFPS {
                QMEPicker(options: FrameRates.all.map { ($0.label, $0.label) }, selected: FrameRates.label(f)) { label in
                    if let r = FrameRates.all.first(where: { $0.label == label }) { model.setConformFPS(r.value) }
                }
                .disabled(locked).opacity(locked ? 0.5 : 1)
                Hint(constantHint)
            } else {
                Hint(sameAsSourceHint)
            }
        }
    }

    // MARK: Actions and texts

    private func commit(start a: Double, end b: Double) {
        let t = TrimRange(start: a, end: b)
        model.setTrim(t.isWhole(duration: duration) ? nil : t)
    }

    private static func nearestRate(to fps: Double?) -> Double {
        guard let fps else { return FrameRates.defaultRate }
        return FrameRates.all.min { abs($0.value - fps) < abs($1.value - fps) }?.value ?? FrameRates.defaultRate
    }

    private var trimHint: String {
        let n = FrameGrid.frameCount(start: start, end: end, fps: fps)
        let approx = job.report?.isVFR == true ? "About " : ""
        let frames = "\(approx)\(n) frames."
        if s.copyVideo { return frames + " A copy can start on any frame, not only on keyframes." }
        return frames + " In and Out snap to frames; audio is cut to the sample."
    }

    private var sourceRate: String {
        guard let r = job.report else { return "the source rate" }
        let f = r.fps.map { Fmt.fps(FrameGrid.gridRate($0)) } ?? "?"
        return r.isVFR ? "variable (~\(f) fps)" : "constant \(f) fps"
    }

    private var sameAsSourceHint: String {
        guard job.report != nil else { return "Frames keep the source's own timing." }
        return "Source is \(sourceRate). Frames keep the source's own timing."
    }

    private var constantHint: String {
        guard let target = s.conformFPS else { return "" }
        let label = FrameRates.label(target)
        if multi {
            let rates = jobs.compactMap { $0.report?.fps }.map(FrameGrid.gridRate)
            let all = jobs.allSatisfy { $0.report != nil }
            let how: String
            if all, rates.allSatisfy({ abs($0 - target) <= 0.0005 }) { how = "frames are kept as they are" }
            else if all, rates.allSatisfy({ $0 > target + 0.0005 }) { how = "frames will be skipped to reach \(label)" }
            else if all, rates.allSatisfy({ $0 < target - 0.0005 }) { how = "frames will be held to reach \(label)" }
            else { how = "frames are skipped or held to reach \(label)" }
            let vfr = jobs.allSatisfy { $0.report?.isVFR == true } ? "Both sources are variable" : "Sources differ"
            return "Applies to \(jobs.count) jobs. \(vfr): \(how)."
        }
        return "Source is \(sourceRate). Each output frame shows the source frame nearest its middle, so picture and sound stay within half a frame. Audio is never stretched."
    }

    private func lockLine(_ text: String, icon: String?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if let icon { Image(systemName: icon).font(Theme.icon(Theme.iconS)) }
            Text(text).font(Theme.fontXS()).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.faint)
    }
}

// MARK: - Range bar

/// ~10 frames of the source with the kept range framed in accent; the dimmed rest is cut away.
/// Handles are 12 pt wide hit areas (resize cursor, lighter on hover) and snap to the source's frame grid.
struct TrimBar: View {
    let model: AppModel
    let job: Job
    let interactive: Bool

    private var d: Double { max(job.report?.duration ?? 0, 0.001) }
    private var fps: Double { FrameGrid.gridRate(job.gridFPS) }

    var body: some View {
        let a = min(max(job.trim?.start ?? 0, 0), d), b = min(max(job.trim?.end ?? d, a), d)
        GeometryReader { geo in
            let w = geo.size.width
            let xa = CGFloat(a / d) * w, xb = CGFloat(b / d) * w
            ZStack(alignment: .topLeading) {
                filmstrip(width: w)
                Rectangle().fill(Theme.mask).frame(width: xa)
                Rectangle().fill(Theme.mask).frame(width: max(w - xb, 0)).offset(x: xb)
                RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.accent, lineWidth: 2)
                    .frame(width: max(xb - xa, 0)).offset(x: xa).allowsHitTesting(false)
                if interactive {
                    TrimHandle { x in move(in: true, x: x, width: w, a: a, b: b) }.offset(x: xa - 6)
                    TrimHandle { x in move(in: false, x: x, width: w, a: a, b: b) }.offset(x: xb - 6)
                }
            }
            .coordinateSpace(name: "trimbar")
        }
        .frame(height: Theme.trimBarH)
        .background(Theme.sunken)
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1).allowsHitTesting(false))
        .opacity(interactive ? 1 : 0.45)
        .onAppear { model.requestFilmstrip(job) }
        .onChange(of: job.report?.duration) { _, _ in model.requestFilmstrip(job) }
    }

    @ViewBuilder private func filmstrip(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<Filmstrip.count, id: \.self) { i in
                if i < job.filmstrip.count {
                    Image(nsImage: job.filmstrip[i]).resizable().scaledToFill()
                        .frame(width: width / CGFloat(Filmstrip.count), height: Theme.trimBarH).clipped().opacity(0.9)
                } else {
                    Rectangle().fill(i.isMultiple(of: 2) ? Theme.raised : Theme.sunken)
                        .frame(width: width / CGFloat(Filmstrip.count), height: Theme.trimBarH)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func move(in isIn: Bool, x: CGFloat, width: CGFloat, a: Double, b: Double) {
        guard width > 0 else { return }
        let raw = Double(min(max(x / width, 0), 1)) * d
        let t = FrameGrid.snap(raw, fps: fps, duration: d)
        let step = 1 / fps
        var na = a, nb = b
        if isIn { na = max(min(t, b - step), 0) } else { nb = min(max(t, a + step), d) }
        let r = TrimRange(start: na, end: nb)
        model.setTrim(r.isWhole(duration: d) ? nil : r)
    }
}

private struct TrimHandle: View {
    let onDrag: (CGFloat) -> Void
    @State private var hover = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2).fill(hover ? Color(hex: 0x7cc6ff) : Theme.accent)
                .frame(width: 4, height: 24)
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color(hex: 0x05070a, opacity: 0.6), lineWidth: 2))
        }
        .frame(width: 12).frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hover = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .onDisappear { if hover { NSCursor.pop(); hover = false } }
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("trimbar")).onChanged { onDrag($0.location.x) })
    }
}

// MARK: - Time field

/// `mm:ss.mmm`. Commits on Return / focus loss; text that does not parse puts the old value back.
struct TimeField: View {
    /// Read live from the model (never a copy captured at render time); nil shows "—".
    let value: () -> Double?
    var bad = false
    var enabled = true
    let onCommit: (Double) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .font(Theme.monoSM)
            .foregroundStyle(bad ? Theme.down : (enabled ? Theme.text : Theme.faint))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 4)
            .frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(bad ? Theme.down : Theme.line, lineWidth: 1))
            .disabled(!enabled)
            .focused($focused)
            .onSubmit(commit)
            .onChange(of: focused) { _, now in if !now { commit() } }
            .onChange(of: value()) { _, _ in sync() }
            .onAppear(perform: sync)
    }

    private func sync() { text = value().map(FrameGrid.format) ?? "—" }

    private func commit() {
        guard enabled else { return }
        // Unchanged text (as displayed) is not an edit: re-snapping a whole-file Out must not create a trim.
        if let v = FrameGrid.parse(text), value().map(FrameGrid.format) != text { onCommit(v) }
        // Show the snapped / accepted value once the model has applied the edit (or the old one if refused).
        Task { @MainActor in sync() }
    }
}

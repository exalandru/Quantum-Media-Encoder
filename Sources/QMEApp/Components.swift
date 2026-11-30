import SwiftUI

// MARK: - Tag

enum TagStyle { case plain, live, warn, down, acc }

struct Tag: View {
    let text: String
    var style: TagStyle = .plain
    var mono = false
    var icon: String? = nil
    var spinner = false
    var dot = false
    var truncate = false

    var body: some View {
        HStack(spacing: 6) {
            if dot { Circle().fill(fg).frame(width: Theme.dotSize, height: Theme.dotSize) }
            if spinner { Spinner(color: fg) }
            if let icon { Image(systemName: icon).font(Theme.icon(Theme.iconS, .semibold)) }
            Text(text)
                .font(mono ? Theme.mono : Theme.fontXS())
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 9)
        .frame(height: Theme.hTag)
        .background(Capsule().fill(bg))
        .fixedSize(horizontal: !truncate, vertical: true)
    }
    var fg: Color { switch style { case .plain: Theme.muted; case .live: Theme.live; case .warn: Theme.warn; case .down: Theme.down; case .acc: Theme.accent } }
    var bg: Color { switch style { case .plain: Theme.raised; case .live: Theme.liveTint; case .warn: Theme.warnTint; case .down: Theme.downTint; case .acc: Theme.accentTint } }
}

struct Spinner: View {
    var color: Color
    @State private var spin = false
    var body: some View {
        Circle().trim(from: 0, to: 0.75)
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: Theme.spinnerSize, height: Theme.spinnerSize)
            .rotationEffect(.degrees(spin ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spin)
            .onAppear { spin = true }
    }
}

struct HeaderLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 12, weight: .semibold)).tracking(0.96).foregroundStyle(Theme.faint).lineLimit(1)
    }
}

// MARK: - Buttons

struct QMEButtonStyle: ButtonStyle {
    enum Kind { case normal, primary, ghost }
    var kind: Kind = .normal
    func makeBody(configuration: Configuration) -> some View {
        StyledButtonBody(configuration: configuration, kind: kind)
    }
}

private struct StyledButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: QMEButtonStyle.Kind
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        configuration.label
            .font(Theme.fontSM(kind == .primary ? .semibold : .regular))
            .foregroundStyle(fg)
            .padding(.horizontal, 14)
            .frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(bg))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(border, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            .onHover { hover = $0 }
    }
    var fg: Color {
        switch kind {
        case .primary: Theme.onAccent
        case .ghost: hover ? Theme.text : Theme.muted
        case .normal: Theme.text
        }
    }
    var bg: Color {
        switch kind {
        case .primary: hover ? Color(hex: 0x7cc6ff) : Theme.accent
        case .normal: hover ? Theme.raised : Theme.sunken
        case .ghost: hover ? Theme.raised : .clear
        }
    }
    var border: Color {
        switch kind {
        case .primary: Theme.accent
        case .normal: Theme.line
        case .ghost: .clear
        }
    }
}

/// Icon + label row used inside buttons (icon 16, gap 8).
struct ButtonLabel: View {
    let symbol: String
    let title: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(Theme.icon(Theme.iconL))
            Text(title)
        }
    }
}

struct IconButton: View {
    enum Kind { case toolbar, row, thumb }
    let symbol: String
    var kind: Kind = .toolbar
    var on = false
    var danger = false
    var help: String
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Theme.icon(kind == .toolbar ? Theme.iconL : Theme.iconS))
                .foregroundStyle(fg)
                .frame(width: side, height: side)
                .background(RoundedRectangle(cornerRadius: radius).fill(bg))
                .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(border, lineWidth: kind == .thumb ? 0 : 1))
                .contentShape(RoundedRectangle(cornerRadius: radius))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hover = $0 }
        .help(help)
    }

    var side: CGFloat { kind == .toolbar ? Theme.hL : Theme.hS }
    var radius: CGFloat { kind == .toolbar ? Theme.radius : Theme.radiusOverlay }
    var fg: Color {
        if on { return Theme.accent }
        if hover && enabled { return danger ? Color(hex: 0x1a0606) : Theme.text }
        return kind == .thumb ? Theme.text : Theme.muted
    }
    var bg: Color {
        if on { return Theme.accentTint }
        if hover && enabled { return danger ? Theme.down : Theme.raised }
        return kind == .thumb ? Theme.overlayDark : Theme.sunken
    }
    var border: Color {
        if on { return Theme.accentLine }
        if hover && enabled && danger { return Theme.down }
        return Theme.line
    }
}

// MARK: - Segmented control

struct SegItem<ID: Hashable>: Identifiable {
    let id: ID
    let label: String
    var count: Int? = nil
    var enabled = true
}

struct QMESegmented<ID: Hashable>: View {
    let items: [SegItem<ID>]
    let selected: ID?
    var full = false
    let onSelect: (ID) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                Button { onSelect(item.id) } label: {
                    HStack(spacing: 6) {
                        Text(item.label).lineLimit(1).truncationMode(.middle)
                        if let n = item.count {
                            Text("\(n)").font(Theme.mono).foregroundStyle(Theme.faint)
                        }
                    }
                    .font(Theme.fontSM())
                    .foregroundStyle(item.id == selected ? Theme.text : Theme.muted)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: full ? .infinity : nil, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: Theme.radiusSeg).fill(item.id == selected ? Theme.raised : .clear))
                    .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSeg))
                }
                .buttonStyle(.plain)
                .disabled(!item.enabled)
                .opacity(item.enabled ? 1 : 0.4)
            }
        }
        .padding(3)
        .frame(height: Theme.hL)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
        .fixedSize(horizontal: !full, vertical: true)
    }
}

// MARK: - Picker / fields

struct QMEPicker<ID: Hashable>: View {
    let options: [(id: ID, label: String)]
    let selected: ID?
    var currentLabel: String? = nil
    /// Options shown but not selectable; `disabledHelp` is the tooltip explaining why.
    var disabledIDs: Set<ID> = []
    var disabledHelp: String? = nil
    /// A separator line is drawn before these options.
    var separatorBefore: Set<ID> = []
    let onSelect: (ID) -> Void

    var body: some View {
        Menu {
            ForEach(options.indices, id: \.self) { i in
                if separatorBefore.contains(options[i].id) { Divider() }
                Button(options[i].label) { onSelect(options[i].id) }
                    .disabled(disabledIDs.contains(options[i].id))
            }
        } label: {
            HStack {
                Text(currentLabel ?? options.first(where: { $0.id == selected })?.label ?? "—")
                    .font(Theme.fontSM()).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(Theme.icon(10, .semibold)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 12)
            .frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(disabledIDs.isEmpty ? "" : (disabledHelp ?? ""))
    }
}

/// Number field (mono, centred) for sizes and crop. Empty text = no value.
struct NumField: View {
    let placeholder: String
    @Binding var text: String
    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(Theme.monoSM).foregroundStyle(Theme.text)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8)
            .frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// Read-only mono field, used for engine capabilities that do not exist yet.
struct DisabledField: View {
    let text: String
    var body: some View {
        Text(text).font(Theme.monoSM).foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity)
            .frame(height: Theme.hL)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.sunken))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
            .opacity(0.5)
    }
}

struct FieldLabel<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.fontXS()).foregroundStyle(Theme.muted)
            content
        }
    }
}

struct QMEProgressBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.line)
                Capsule().fill(Theme.accent).frame(width: max(0, min(1, fraction)) * geo.size.width)
            }
        }
        .frame(height: Theme.progressH)
    }
}

// MARK: - Wrapping layout (tags)

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (i, p) in result.points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        var points: [CGPoint] = []
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            points.append(CGPoint(x: x, y: y))
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), points)
    }
}

/// Makes the hidden-title-bar toolbar draggable.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView { override var mouseDownCanMoveWindow: Bool { true } }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

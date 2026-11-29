import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255, opacity: opacity)
    }
}

/// Tokens copied from the :root block of .hermes/mockups/qme-main.html.
enum Theme {
    static let bg = Color(hex: 0x0d1117)
    static let panel = Color(hex: 0x151b24)
    static let raised = Color(hex: 0x1c242f)
    static let sunken = Color(hex: 0x10151c)
    static let line = Color(hex: 0x232c3a)
    static let lineSoft = Color(hex: 0x1a212b)
    static let fieldset = Color(hex: 0x1b2330)
    static let text = Color(hex: 0xe8edf5)
    static let muted = Color(hex: 0x93a1b5)
    static let faint = Color(hex: 0x5f6d80)
    static let accent = Color(hex: 0x5eb8ff)
    static let accentLine = Color(hex: 0x1d6fb8)
    static let live = Color(hex: 0x4ade80)
    static let warn = Color(hex: 0xfbbf24)
    static let down = Color(hex: 0xf87171)
    static let liveTint = Color(hex: 0x4ade80, opacity: 0.15)
    static let warnTint = Color(hex: 0xfacc15, opacity: 0.15)
    static let downTint = Color(hex: 0xf87171, opacity: 0.15)
    static let accentTint = Color(hex: 0x5eb8ff, opacity: 0.16)
    static let window = Color(hex: 0x05070a)
    static let windowBorder = Color(hex: 0x2a3342)

    static let s1: CGFloat = 6, s2: CGFloat = 10, s3: CGFloat = 16, s4: CGFloat = 24, s5: CGFloat = 36
    static let radius: CGFloat = 8, radiusLg: CGFloat = 12, radiusXl: CGFloat = 18
    static let controlH: CGFloat = 32

    static func fontXS(_ w: Font.Weight = .regular) -> Font { .system(size: 12, weight: w) }
    static func fontSM(_ w: Font.Weight = .regular) -> Font { .system(size: 13, weight: w) }
    static func fontMD(_ w: Font.Weight = .regular) -> Font { .system(size: 14, weight: w) }
    static let mono = Font.system(size: 12, design: .monospaced)
}

// MARK: - Components

enum TagStyle { case plain, live, warn, down, acc }

struct Tag: View {
    let text: String
    var style: TagStyle = .plain
    var mono = false
    var height: CGFloat = 22
    var body: some View {
        Text(text)
            .font(mono ? Theme.mono : Theme.fontXS())
            .foregroundStyle(fg)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(height: height)
            .background(Capsule().fill(bg))
            .fixedSize()
    }
    var fg: Color { switch style { case .plain: Theme.muted; case .live: Theme.live; case .warn: Theme.warn; case .down: Theme.down; case .acc: Theme.accent } }
    var bg: Color { switch style { case .plain: Theme.raised; case .live: Theme.liveTint; case .warn: Theme.warnTint; case .down: Theme.downTint; case .acc: Theme.accentTint } }
}

struct HeaderLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 12, weight: .semibold)).tracking(0.96).foregroundStyle(Theme.faint).lineLimit(1)
    }
}

struct QMEButtonStyle: ButtonStyle {
    enum Kind { case normal, primary, ghost, danger }
    var kind: Kind = .normal
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.fontSM(.semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 14)
            .frame(height: Theme.controlH)
            .background(bg(configuration))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(border, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
    var fg: Color { switch kind { case .primary: Color(hex: 0x06121f); case .danger: Theme.down; case .normal, .ghost: Theme.text } }
    func bg(_ c: Configuration) -> Color {
        switch kind {
        case .primary: return Theme.accent
        case .danger: return Theme.downTint
        case .normal: return Theme.sunken
        case .ghost: return Theme.panel
        }
    }
    var border: Color { switch kind { case .primary: Theme.accent; case .danger: Theme.down; case .normal: Theme.line; case .ghost: Theme.lineSoft } }
}

struct QMESegmentedPill: View {
    let options: [String]
    @Binding var selected: Int
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                Button(options[i]) { selected = i }
                    .font(Theme.fontSM())
                    .foregroundStyle(i == selected ? Theme.text : Theme.muted)
                    .padding(.horizontal, 11)
                    .frame(height: Theme.controlH)
                    .background(i == selected ? Theme.raised : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(2)
        .background(Theme.sunken)
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// Determinate progress bar: sunken track, accent fill, Theme tokens only.
struct QMEProgressBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.sunken)
                Capsule().fill(Theme.accent)
                    .frame(width: max(0, min(1, fraction)) * geo.size.width)
            }
        }
        .frame(height: 8)
        .overlay(Capsule().strokeBorder(Theme.line, lineWidth: 1))
    }
}

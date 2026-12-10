import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255, opacity: opacity)
    }
}

/// Tokens copied from the :root block of .hermes/mockups/qme-main-v2.html.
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
    static let accent = Color(hex: 0x4ade80)
    static let accentLine = Color(hex: 0x1f8a4c)
    static let accentHover = Color(hex: 0x86efac)
    static let live = Color(hex: 0x4ade80)
    static let warn = Color(hex: 0xfbbf24)
    static let down = Color(hex: 0xf87171)
    static let liveTint = Color(hex: 0x4ade80, opacity: 0.15)
    static let warnTint = Color(hex: 0xfacc15, opacity: 0.15)
    static let downTint = Color(hex: 0xf87171, opacity: 0.15)
    static let accentTint = Color(hex: 0x4ade80, opacity: 0.16)
    static let overlayDark = Color(hex: 0x0d1117, opacity: 0.72)
    static let shade = Color(hex: 0x0d1117, opacity: 0.45)
    /// Import sheet backdrop (mockup `.dim`: rgba(5,7,10,.55) + blur 3px).
    static let sheetBackdrop = Color(hex: 0x05070a, opacity: 0.55)
    static let sheetBackdropBlur: CGFloat = 3
    /// Trim bar: the cut-away part of the filmstrip (mockup `.e3-mask`).
    static let mask = Color(hex: 0x05070a, opacity: 0.68)
    static let onAccent = Color(hex: 0x05170c)
    static let window = Color(hex: 0x05070a)
    static let windowBorder = Color(hex: 0x2a3342)
    static let presetViolet = Color(hex: 0xa78bfa)

    // Spacing and radii.
    static let s1: CGFloat = 6, s2: CGFloat = 10, s3: CGFloat = 16, s4: CGFloat = 24, s5: CGFloat = 36
    static let radius: CGFloat = 8, radiusLg: CGFloat = 12, radiusXl: CGFloat = 18
    static let radiusOverlay: CGFloat = 7, radiusDrop: CGFloat = 24, radiusSeg: CGFloat = 6

    // v2 size system: two control heights only.
    static let hL: CGFloat = 32        // buttons, fields, pickers, segmented, toolbar icon buttons
    static let hS: CGFloat = 28        // overlay icons, per-job hover actions
    static let hTag: CGFloat = 22
    static let iconL: CGFloat = 16
    static let iconS: CGFloat = 14
    static let controlH = hL

    // Layout tokens.
    static let toolbarH: CGFloat = 52
    static let statusH: CGFloat = 30
    static let inspectorW: CGFloat = 380
    static let thumbW: CGFloat = 288
    static let thumbH: CGFloat = 162    // 16:9 of thumbW
    static let progressH: CGFloat = 6
    static let addRowH: CGFloat = 64
    static let sectionH: CGFloat = 44
    static let dropW: CGFloat = 760
    static let glyphBox: CGFloat = 64
    static let glyphIcon: CGFloat = 30
    static let trafficLightsInset: CGFloat = 78
    static let dotSize: CGFloat = 7
    static let spinnerSize: CGFloat = 11
    static let pctW: CGFloat = 40
    static let dividerH: CGFloat = 20
    static let presetBarW: CGFloat = 22
    static let presetBarH: CGFloat = 3
    static let scrubH: CGFloat = 3
    static let trimBarH: CGFloat = 56

    static func fontXS(_ w: Font.Weight = .regular) -> Font { .system(size: 12, weight: w) }
    static func fontSM(_ w: Font.Weight = .regular) -> Font { .system(size: 13, weight: w) }
    static func fontMD(_ w: Font.Weight = .regular) -> Font { .system(size: 14, weight: w) }
    static func fontLG(_ w: Font.Weight = .semibold) -> Font { .system(size: 17, weight: w) }
    static let fontJob = Font.system(size: 15, weight: .semibold)
    static let fontBig = Font.system(size: 22, weight: .semibold)
    static let mono = Font.system(size: 12, design: .monospaced)
    static let monoSM = Font.system(size: 13, design: .monospaced)
    static func icon(_ size: CGFloat, _ w: Font.Weight = .medium) -> Font { .system(size: size, weight: w) }
}

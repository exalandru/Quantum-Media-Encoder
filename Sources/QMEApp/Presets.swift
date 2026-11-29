import SwiftUI
import QMEAppModel

// The preset model itself (built-ins, user presets, library rules) lives in QMEAppModel.
extension Preset {
    var accent: Color { Color(hex: accentHex) }
}

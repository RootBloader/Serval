import SwiftUI

/// Serval Black, the app's one palette. Values are sRGB.
///
/// Every color with a meaning comes from here. The accent is `gold`, stored in
/// `AccentColor.colorset` so that system controls pick it up, & the app icon
/// repeats `gold` & `ground`. Change them together.
nonisolated enum ServalPalette {
    // The icon & the connecting backdrop. `ground` sits behind white text, so it
    // stays dark.
    static let ground: UInt32 = 0x0D0D10
    static let graphite: UInt32 = 0x26262E
    static let smoke: UInt32 = 0x4A4650
    static let gold: UInt32 = 0xE9B44C
    static let bronze: UInt32 = 0x7A4A1E

    /// Red, green & blue, each 0 to 1.
    static func rgb(_ hex: UInt32) -> SIMD3<Float> {
        SIMD3(Float(hex >> 16 & 0xFF), Float(hex >> 8 & 0xFF), Float(hex & 0xFF)) / 255
    }

    fileprivate static func color(_ hex: UInt32) -> Color {
        let rgb = rgb(hex)
        return Color(.sRGB, red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }
}

/// Status colors. Gold is for controls & selection, never for a status. These
/// keep clear of it & of each other, & all read at 4.5 to 1 or better on a panel.
extension ShapeStyle where Self == Color {
    /// Text & symbols on a gold fill, where white is under 2 to 1.
    static var servalOnGold: Color { ServalPalette.color(ServalPalette.ground) }
    /// Working, connected or finished. The green of a macOS window's zoom button.
    static var servalReady: Color { ServalPalette.color(0x2ABF00) }
    /// Something in progress that needs nothing.
    static var servalInfo: Color { ServalPalette.color(0x7FB7E0) }
    /// Needs a look, or is already recovering.
    static var servalWarning: Color { ServalPalette.color(0xFF7A59) }
    /// Failed, destructive, or costing the stream until it's fixed.
    static var servalError: Color { ServalPalette.color(0xFF4D7E) }
}

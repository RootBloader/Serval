import CMoonlight

/// Holds the stateless button conversion.
///
/// Stateful motion, two-axis scrolling, and gesture translation live in
/// ``PointerInputPipeline`` so fractions can carry between samples.
public struct MouseEventTranslator: Sendable {
    /// High-resolution protocol units in one AppKit scrolling point.
    ///
    /// AppKit's default conversion is ten points per line. The protocol uses
    /// 120 units per wheel click, leaving twelve units per point.
    public static let highResolutionUnitsPerPoint = 12.0

    /// The protocol's button constant for an `NSEvent.buttonNumber`, or nil
    /// for a button the protocol cannot carry.
    ///
    /// macOS numbers buttons 0, 1, 2 as left, right, middle; the protocol
    /// orders them left, middle, right, so the two swap places. Buttons 3 and
    /// 4 are the back and forward buttons of a five-button mouse, which the
    /// protocol calls X1 and X2. A mouse with more buttons than that reports 5
    /// and up, and there is nowhere to put them.
    public static func buttonCode(for buttonNumber: Int) -> Int32? {
        switch buttonNumber {
        case 0: BUTTON_LEFT
        case 1: BUTTON_RIGHT
        case 2: BUTTON_MIDDLE
        case 3: BUTTON_X1
        case 4: BUTTON_X2
        default: nil
        }
    }
}

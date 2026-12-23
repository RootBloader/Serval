import AppKit
import CMoonlight
import Testing
@testable import MoonlightCore

// Nothing here opens a window, installs an event monitor, or connects to a
// host. These are the mapping tables and the modifier state machine, which is
// all of the input path that can be wrong in a way a test can see.

@Suite struct KeyboardKeyCodeTests {
    // The pairs are (macOS virtual key code, Win32 VK code). Both sets are
    // positional, so these are physical keys, not characters.

    @Test(arguments: [
        (UInt16(0x00), Int16(0x41)),  // A
        (UInt16(0x0B), Int16(0x42)),  // B
        (UInt16(0x08), Int16(0x43)),  // C
        (UInt16(0x2E), Int16(0x4D)),  // M
        (UInt16(0x01), Int16(0x53)),  // S
        (UInt16(0x0D), Int16(0x57)),  // W
        (UInt16(0x06), Int16(0x5A))   // Z
    ])
    func letters(macKeyCode: UInt16, expected: Int16) {
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: macKeyCode) == expected)
    }

    @Test(arguments: [
        (UInt16(0x1D), Int16(0x30)),  // 0
        (UInt16(0x12), Int16(0x31)),  // 1
        (UInt16(0x14), Int16(0x33)),  // 3
        (UInt16(0x19), Int16(0x39))   // 9
    ])
    func digits(macKeyCode: UInt16, expected: Int16) {
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: macKeyCode) == expected)
    }

    @Test(arguments: [
        (UInt16(0x7B), Int16(0x25)),  // Left
        (UInt16(0x7C), Int16(0x27)),  // Right
        (UInt16(0x7D), Int16(0x28)),  // Down
        (UInt16(0x7E), Int16(0x26))   // Up
    ])
    func arrows(macKeyCode: UInt16, expected: Int16) {
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: macKeyCode) == expected)
    }

    @Test(arguments: [
        (UInt16(0x7A), Int16(0x70)),  // F1
        (UInt16(0x78), Int16(0x71)),  // F2
        (UInt16(0x63), Int16(0x72)),  // F3
        (UInt16(0x6F), Int16(0x7B)),  // F12
        (UInt16(0x5A), Int16(0x83))   // F20
    ])
    func functionKeys(macKeyCode: UInt16, expected: Int16) {
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: macKeyCode) == expected)
    }

    @Test func namedKeys() {
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x35) == 0x1B)  // Escape
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x24) == 0x0D)  // Return
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x30) == 0x09)  // Tab
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x31) == 0x20)  // Space
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x33) == 0x08)  // Backspace
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x75) == 0x2E)  // Forward delete
        // The context-menu key of a PC keyboard on a Mac. macOS reports it as
        // 0x6E, between F10 and F12, and Windows calls it VK_APPS.
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x6E) == 0x5D)
    }

    /// The keys whose macOS number looks like it should mean something else.
    /// Every one of these is a place a table built by pattern rather than by
    /// lookup goes wrong.
    @Test func keysWhoseMacCodeMisleads() {
        // macOS 0x17 is the fifth digit key by number but it is 5, not 6;
        // 0x16 is 6. Swapping them is the classic table bug.
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x17) == 0x35)  // 5
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x16) == 0x36)  // 6
        // macOS 0x06 is Z, not the digit its position in the table suggests.
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x06) == 0x5A)  // Z
        // macOS 0x59 is keypad 7 (VK_NUMPAD7), not VK_9.
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x59) == 0x67)
        // macOS 0x4C is the keypad Enter, which the host sees as Return.
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x4C) == 0x0D)
        // macOS 0x2A is backslash (VK_OEM_5), a code with no relation to any
        // ASCII value of the character it prints.
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x2A) == 0xDC)
    }

    @Test func unmappedKeysReturnNil() {
        // JIS-only keys and the ones macOS never sends: no Win32 counterpart,
        // so nothing is sent rather than something wrong.
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x5D) == nil)  // Yen
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x5E) == nil)  // Underscore
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x66) == nil)  // Eisu
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x68) == nil)  // Kana
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x51) == nil)  // Keypad =
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0x3F) == nil)  // fn
        #expect(KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: 0xFF) == nil)
    }
}

@Suite struct KeyboardModifierTests {
    @Test func maskUsesTheProtocolBits() {
        #expect(KeyboardEventTranslator.modifierMask(from: []) == 0)
        #expect(KeyboardEventTranslator.modifierMask(from: .shift) == UInt8(MODIFIER_SHIFT))
        #expect(KeyboardEventTranslator.modifierMask(from: .control) == UInt8(MODIFIER_CTRL))
        #expect(KeyboardEventTranslator.modifierMask(from: .option) == UInt8(MODIFIER_ALT))
        #expect(KeyboardEventTranslator.modifierMask(from: .command) == UInt8(MODIFIER_META))
        #expect(KeyboardEventTranslator.modifierMask(from: [.shift, .command]) == 0x09)
        // Caps Lock has no bit in the mask.
        #expect(KeyboardEventTranslator.modifierMask(from: [.capsLock, .shift]) == UInt8(MODIFIER_SHIFT))
    }

    @Test func shiftDownThenUpIsOnePressAndOneRelease() {
        var translator = KeyboardEventTranslator()

        let down = translator.modifierChanges(to: .shift)
        #expect(down.count == 1)
        #expect(down.first?.keyCode == 0xA0)  // VK_LSHIFT
        #expect(down.first?.pressed == true)

        let up = translator.modifierChanges(to: [])
        #expect(up.count == 1)
        #expect(up.first?.keyCode == 0xA0)
        #expect(up.first?.pressed == false)
    }

    @Test func twoModifiersAtOnceProduceTwoPresses() {
        var translator = KeyboardEventTranslator()
        let changes = translator.modifierChanges(to: [.shift, .command])
        let allPressed = changes.allSatisfy(\.pressed)
        #expect(changes.count == 2)
        #expect(allPressed)
        #expect(changes.map(\.keyCode) == [0xA0, 0x5B])  // VK_LSHIFT, VK_LWIN
    }

    @Test func releasingTwoModifiersProducesTwoReleases() {
        var translator = KeyboardEventTranslator()
        _ = translator.modifierChanges(to: [.shift, .command])
        let changes = translator.modifierChanges(to: [])
        let allReleased = changes.allSatisfy { !$0.pressed }
        #expect(changes.count == 2)
        #expect(allReleased)
        #expect(changes.map(\.keyCode) == [0xA0, 0x5B])
    }

    @Test func noChangeProducesNothing() {
        var translator = KeyboardEventTranslator()
        #expect(translator.modifierChanges(to: []).isEmpty)
        _ = translator.modifierChanges(to: [.control])
        #expect(translator.modifierChanges(to: .control).isEmpty)
        // A flag this does not track changing on its own is not a change.
        #expect(translator.modifierChanges(to: [.control, .numericPad]).isEmpty)
    }

    @Test func oneModifierSwapsForAnother() {
        var translator = KeyboardEventTranslator()
        _ = translator.modifierChanges(to: .control)
        let changes = translator.modifierChanges(to: .option)
        let controlUp = changes.contains { $0.keyCode == 0xA2 && !$0.pressed }
        let optionDown = changes.contains { $0.keyCode == 0xA4 && $0.pressed }
        #expect(changes.count == 2)
        #expect(controlUp)
        #expect(optionDown)
    }

    @Test func capsLockTravelsAsAKey() {
        var translator = KeyboardEventTranslator()
        let changes = translator.modifierChanges(to: .capsLock)
        #expect(changes.count == 1)
        #expect(changes.first?.keyCode == 0x14)  // VK_CAPITAL
        #expect(changes.first?.pressed == true)
    }

    @Test func resetDiffsAgainstTheStateItWasGiven() {
        var translator = KeyboardEventTranslator()
        _ = translator.modifierChanges(to: [.shift, .control])
        translator.reset(to: [])
        // Nothing is reported for modifiers the translator has been told to
        // forget, so a capture that starts fresh does not release keys the
        // host never saw go down.
        #expect(translator.modifierChanges(to: []).isEmpty)
        #expect(translator.modifierChanges(to: .shift).count == 1)
    }
}

@Suite struct MouseButtonTests {
    @Test func buttonNumbersMapToProtocolButtons() {
        #expect(MouseEventTranslator.buttonCode(for: 0) == BUTTON_LEFT)
        // macOS calls button 1 right and button 2 middle; the protocol numbers
        // them the other way round.
        #expect(MouseEventTranslator.buttonCode(for: 1) == BUTTON_RIGHT)
        #expect(MouseEventTranslator.buttonCode(for: 2) == BUTTON_MIDDLE)
        #expect(MouseEventTranslator.buttonCode(for: 1) == 3)
        #expect(MouseEventTranslator.buttonCode(for: 2) == 2)
        #expect(MouseEventTranslator.buttonCode(for: 3) == BUTTON_X1)
        #expect(MouseEventTranslator.buttonCode(for: 4) == BUTTON_X2)
    }

    @Test func buttonsTheProtocolCannotCarryReturnNil() {
        #expect(MouseEventTranslator.buttonCode(for: 5) == nil)
        #expect(MouseEventTranslator.buttonCode(for: 31) == nil)
        #expect(MouseEventTranslator.buttonCode(for: -1) == nil)
    }
}

import AppKit
import CMoonlight

/// Turns macOS key events into the values `LiSendKeyboardEvent` carries.
///
/// The protocol's key codes are Win32 virtual key codes "interpreted as keys on
/// a US English layout" (`Limelight.h`), so this maps physical positions, not
/// characters. macOS virtual key codes are positional too, which makes the
/// mapping a fixed table: the character a key produces under the user's layout
/// never enters into it, and the host applies its own layout to what it
/// receives. Every other Moonlight client works this way, and a host that is
/// told the character would put the keys in the wrong places for anyone not on
/// a US layout.
///
/// ### State
///
/// Only ``modifierChanges(to:)`` has any. macOS reports modifiers through
/// `flagsChanged`, which carries the set of modifiers that are now down rather
/// than a press or a release, so presses and releases come out of a diff
/// against the previous set. Everything else here is static.
///
/// The stored flags are a raw `UInt` rather than an `NSEvent.ModifierFlags` so
/// the type is `Sendable` without depending on AppKit's annotations.
public struct KeyboardEventTranslator: Sendable {
    /// Device-independent modifier flags as of the last ``modifierChanges(to:)``.
    private var previousFlags: UInt = 0

    public init() {}

    // MARK: - Key codes

    /// The Win32 virtual key code for a macOS virtual key code, or nil when
    /// this key has no counterpart on a US English PC keyboard.
    ///
    /// Nil means "send nothing". The alternative, guessing, puts a key the user
    /// did not press into the game.
    ///
    /// Unmapped on purpose: the JIS-only keys (Yen, Underscore, Eisu, Kana,
    /// keypad comma), `fn`, and keypad `=`, which has no Win32 code that
    /// Windows itself generates.
    ///
    /// Modifier keys are here for completeness, mapped to the side-specific
    /// codes (`VK_LSHIFT`, `VK_RSHIFT`, and so on) because a key code names one
    /// physical key. In practice macOS never delivers them through `keyDown`;
    /// they arrive as `flagsChanged` and go through ``modifierChanges(to:)``,
    /// which cannot tell the sides apart. See that method.
    public static func windowsKeyCode(forMacKeyCode macKeyCode: UInt16) -> Int16? {
        switch macKeyCode {
        // Letters. VK_A ... VK_Z are 0x41 ... 0x5A, in alphabetical order;
        // the macOS codes are in no order at all.
        case 0x00: 0x41  // A
        case 0x0B: 0x42  // B
        case 0x08: 0x43  // C
        case 0x02: 0x44  // D
        case 0x0E: 0x45  // E
        case 0x03: 0x46  // F
        case 0x05: 0x47  // G
        case 0x04: 0x48  // H
        case 0x22: 0x49  // I
        case 0x26: 0x4A  // J
        case 0x28: 0x4B  // K
        case 0x25: 0x4C  // L
        case 0x2E: 0x4D  // M
        case 0x2D: 0x4E  // N
        case 0x1F: 0x4F  // O
        case 0x23: 0x50  // P
        case 0x0C: 0x51  // Q
        case 0x0F: 0x52  // R
        case 0x01: 0x53  // S
        case 0x11: 0x54  // T
        case 0x20: 0x55  // U
        case 0x09: 0x56  // V
        case 0x0D: 0x57  // W
        case 0x07: 0x58  // X
        case 0x10: 0x59  // Y
        case 0x06: 0x5A  // Z

        // Digits along the top row. VK_0 ... VK_9 are 0x30 ... 0x39, which is
        // ASCII; macOS numbers them 1-4, then 6, then 5, then 9, 7, 8, 0.
        case 0x1D: 0x30  // 0
        case 0x12: 0x31  // 1
        case 0x13: 0x32  // 2
        case 0x14: 0x33  // 3
        case 0x15: 0x34  // 4
        case 0x17: 0x35  // 5
        case 0x16: 0x36  // 6
        case 0x1A: 0x37  // 7
        case 0x1C: 0x38  // 8
        case 0x19: 0x39  // 9

        // Punctuation, as the OEM codes a US layout produces.
        case 0x18: 0xBB  // = VK_OEM_PLUS
        case 0x1B: 0xBD  // - VK_OEM_MINUS
        case 0x21: 0xDB  // [ VK_OEM_4
        case 0x1E: 0xDD  // ] VK_OEM_6
        case 0x27: 0xDE  // ' VK_OEM_7
        case 0x29: 0xBA  // ; VK_OEM_1
        case 0x2A: 0xDC  // \ VK_OEM_5
        case 0x2B: 0xBC  // , VK_OEM_COMMA
        case 0x2C: 0xBF  // / VK_OEM_2
        case 0x2F: 0xBE  // . VK_OEM_PERIOD
        case 0x32: 0xC0  // ` VK_OEM_3
        case 0x0A: 0xE2  // The extra key on ISO boards, VK_OEM_102

        // Editing and navigation.
        case 0x24: 0x0D  // Return, VK_RETURN
        case 0x30: 0x09  // Tab, VK_TAB
        case 0x31: 0x20  // Space, VK_SPACE
        case 0x33: 0x08  // Delete backwards, VK_BACK
        case 0x35: 0x1B  // Escape, VK_ESCAPE
        case 0x72: 0x2D  // Help, which sits where Insert does, VK_INSERT
        case 0x73: 0x24  // Home, VK_HOME
        case 0x74: 0x21  // Page Up, VK_PRIOR
        case 0x75: 0x2E  // Delete forwards, VK_DELETE
        case 0x77: 0x23  // End, VK_END
        case 0x79: 0x22  // Page Down, VK_NEXT
        case 0x6E: 0x5D  // The Menu key on a PC keyboard attached to a Mac, VK_APPS
        case 0x7B: 0x25  // Left, VK_LEFT
        case 0x7C: 0x27  // Right, VK_RIGHT
        case 0x7D: 0x28  // Down, VK_DOWN
        case 0x7E: 0x26  // Up, VK_UP

        // Function keys. VK_F1 ... VK_F20 run 0x70 ... 0x83 without gaps.
        case 0x7A: 0x70  // F1
        case 0x78: 0x71  // F2
        case 0x63: 0x72  // F3
        case 0x76: 0x73  // F4
        case 0x60: 0x74  // F5
        case 0x61: 0x75  // F6
        case 0x62: 0x76  // F7
        case 0x64: 0x77  // F8
        case 0x65: 0x78  // F9
        case 0x6D: 0x79  // F10
        case 0x67: 0x7A  // F11
        case 0x6F: 0x7B  // F12
        case 0x69: 0x7C  // F13
        case 0x6B: 0x7D  // F14
        case 0x71: 0x7E  // F15
        case 0x6A: 0x7F  // F16
        case 0x40: 0x80  // F17
        case 0x4F: 0x81  // F18
        case 0x50: 0x82  // F19
        case 0x5A: 0x83  // F20

        // Keypad. VK_NUMPAD0 ... VK_NUMPAD9 are 0x60 ... 0x69.
        case 0x52: 0x60  // 0
        case 0x53: 0x61  // 1
        case 0x54: 0x62  // 2
        case 0x55: 0x63  // 3
        case 0x56: 0x64  // 4
        case 0x57: 0x65  // 5
        case 0x58: 0x66  // 6
        case 0x59: 0x67  // 7
        case 0x5B: 0x68  // 8
        case 0x5C: 0x69  // 9
        case 0x41: 0x6E  // . VK_DECIMAL
        case 0x43: 0x6A  // * VK_MULTIPLY
        case 0x45: 0x6B  // + VK_ADD
        case 0x4B: 0x6F  // / VK_DIVIDE
        case 0x4E: 0x6D  // - VK_SUBTRACT
        case 0x4C: 0x0D  // Enter, which the host sees as Return, VK_RETURN
        case 0x47: 0x90  // Clear, which sits where Num Lock does, VK_NUMLOCK

        // Modifiers. See the note above.
        case 0x38: 0xA0  // Shift, VK_LSHIFT
        case 0x3C: 0xA1  // Right Shift, VK_RSHIFT
        case 0x3B: 0xA2  // Control, VK_LCONTROL
        case 0x3E: 0xA3  // Right Control, VK_RCONTROL
        case 0x3A: 0xA4  // Option, VK_LMENU
        case 0x3D: 0xA5  // Right Option, VK_RMENU
        case 0x37: 0x5B  // Command, VK_LWIN
        case 0x36: 0x5C  // Right Command, VK_RWIN
        case 0x39: 0x14  // Caps Lock, VK_CAPITAL

        // Media keys, on the rare keyboard that reports them as key events
        // rather than letting macOS swallow them.
        case 0x48: 0xAF  // VK_VOLUME_UP
        case 0x49: 0xAE  // VK_VOLUME_DOWN
        case 0x4A: 0xAD  // VK_VOLUME_MUTE

        default: nil
        }
    }

    // MARK: - Modifiers

    /// The modifier byte for a key event, from the `MODIFIER_*` constants.
    ///
    /// Caps Lock has no bit in the protocol's mask, so it travels as a key of
    /// its own and nothing else.
    public static func modifierMask(from flags: NSEvent.ModifierFlags) -> UInt8 {
        var mask: UInt8 = 0
        if flags.contains(.shift) { mask |= UInt8(MODIFIER_SHIFT) }
        if flags.contains(.control) { mask |= UInt8(MODIFIER_CTRL) }
        if flags.contains(.option) { mask |= UInt8(MODIFIER_ALT) }
        if flags.contains(.command) { mask |= UInt8(MODIFIER_META) }
        return mask
    }

    /// The presses and releases implied by a `flagsChanged` event, in a fixed
    /// order: Shift, Control, Option, Command, Caps Lock.
    ///
    /// Empty when nothing this cares about changed, which is what a repeated or
    /// device-specific flags event usually amounts to.
    ///
    /// The flags macOS makes public say which modifier is down, not which key
    /// it was, so a right Shift arrives here indistinguishable from a left one
    /// and both are reported as `VK_LSHIFT`. That is a cosmetic loss on the
    /// host (a game that binds "left Shift" still sees the key it expects) and
    /// it keeps presses and releases paired, which is what actually matters:
    /// the code sent up is always the code that was sent down.
    public mutating func modifierChanges(to flags: NSEvent.ModifierFlags) -> [(keyCode: Int16, pressed: Bool)] {
        let current = flags.rawValue & NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue
        let previous = previousFlags
        previousFlags = current
        guard current != previous else { return [] }

        var changes: [(keyCode: Int16, pressed: Bool)] = []
        changes.reserveCapacity(Self.trackedModifiers.count)
        for modifier in Self.trackedModifiers {
            let wasDown = previous & modifier.flag != 0
            let isDown = current & modifier.flag != 0
            if wasDown != isDown {
                changes.append((keyCode: modifier.keyCode, pressed: isDown))
            }
        }
        return changes
    }

    /// The modifier key codes currently down, in the same fixed order the
    /// changes come out in.
    ///
    /// This is the state the diff is against, exposed so a synthesized chord
    /// can put the host back exactly where it found it. Reading it does not
    /// change the diff.
    public var downModifierKeyCodes: [Int16] {
        Self.trackedModifiers
            .filter { previousFlags & $0.flag != 0 }
            .map(\.keyCode)
    }

    /// Forgets the previous flags, so the next ``modifierChanges(to:)`` diffs
    /// against `flags` instead.
    ///
    /// Call this when input stops and starts again with `NSEvent.modifierFlags`
    /// as it is at that moment. Without it, a modifier held across the gap
    /// would be reported as a press that already happened, or released twice.
    public mutating func reset(to flags: NSEvent.ModifierFlags = []) {
        previousFlags = flags.rawValue & NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue
    }

    /// The flags this diffs, with the key code each one sends. Fixed order, so
    /// a change to two modifiers at once always reports them the same way.
    private static let trackedModifiers: [(flag: UInt, keyCode: Int16)] = [
        (NSEvent.ModifierFlags.shift.rawValue, 0xA0),    // VK_LSHIFT
        (NSEvent.ModifierFlags.control.rawValue, 0xA2),  // VK_LCONTROL
        (NSEvent.ModifierFlags.option.rawValue, 0xA4),   // VK_LMENU
        (NSEvent.ModifierFlags.command.rawValue, 0x5B),  // VK_LWIN
        (NSEvent.ModifierFlags.capsLock.rawValue, 0x14)  // VK_CAPITAL
    ]
}

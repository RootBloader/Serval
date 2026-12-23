import AppKit
import Foundation

/// A Mac editing chord and the Windows chord it means.
///
/// Not an ``InputActionID``. These are not things Serval does; they are the
/// chords Windows already has, reached by the keys a Mac user's hands already
/// know. Two kinds of translation live here:
///
/// - **Same chord, other modifier.** Command-C is Control-C. Command never
///   crosses as the Windows key while doing it.
/// - **Different chord entirely.** Command-Left is Home, Option-Left is
///   Control-Left, Shift-Command-Z is Control-Y. macOS and Windows simply
///   spell these with different keys, so the key is swapped along with the
///   modifiers.
///
/// ### What this costs
///
/// Every translated chord is a chord Windows no longer receives as itself, and
/// three of those are worth knowing about:
///
/// - Command-arrow was Win-arrow, which snaps and maximizes windows.
/// - Option-arrow was Alt-arrow, which is Back and Forward in a browser.
/// - Command-A was Win-A, which opens the notification centre.
///
/// All three are traded for the text behavior a Mac user gets everywhere else,
/// which is the reason to be streaming a desktop rather than a game. The
/// Control spellings of every one of them still reach Windows untouched.
public struct EditingShortcut: Sendable, Equatable {
    /// What is actually sent to the host.
    ///
    /// Only Control and Shift, because the whole table below needs nothing
    /// else: no Windows editing chord uses Alt, and the Windows key is the one
    /// modifier this translation exists to keep out.
    public struct WindowsChord: Sendable, Equatable {
        /// A Win32 virtual key code.
        public var keyCode: Int16
        public var control: Bool
        public var shift: Bool

        public init(_ keyCode: Int16, control: Bool = false, shift: Bool = false) {
            self.keyCode = keyCode
            self.control = control
            self.shift = shift
        }
    }

    /// The operations the Edit menu can also produce.
    ///
    /// AppKit matches menu key equivalents inside `sendEvent:`, so these six
    /// can arrive through `copy:`, `cut:`, `paste:`, `undo:`, `redo:` and
    /// `selectAll:` as well as through the captured event. The navigation
    /// chords have no menu item and are not in here.
    public enum Operation: Sendable, Equatable, CaseIterable {
        case copy
        case cut
        case paste
        case undo
        case redo
        case selectAll

        public var windowsChord: WindowsChord {
            switch self {
            case .copy: WindowsChord(0x43, control: true)  // VK_C
            case .cut: WindowsChord(0x58, control: true)  // VK_X
            case .paste: WindowsChord(0x56, control: true)  // VK_V
            case .undo: WindowsChord(0x5A, control: true)  // VK_Z
            // Windows spells redo Control-Y. Control-Shift-Z works in some
            // editors and in none of Explorer, Office, or the shell, so Y is
            // what both Mac spellings of redo arrive as.
            case .redo: WindowsChord(0x59, control: true)  // VK_Y
            case .selectAll: WindowsChord(0x41, control: true)  // VK_A
            }
        }
    }

    /// Which modifier the user actually held.
    ///
    /// The distinction is kept because only the Command form has a Windows key
    /// press to suppress on the way out.
    public enum Source: Sendable, Equatable {
        case command
        case control
        /// Option, which reaches Windows as Alt and is displaced rather than
        /// suppressed: Alt held on its own is not a Start-menu problem.
        case option
    }

    public var windowsChord: WindowsChord
    /// A chord sent immediately before ``windowsChord``.
    ///
    /// For the two deletions Windows has no single key for. Deleting to the
    /// start or the end of a line is spelled there as a selection and then a
    /// delete, so that is what is sent: Shift-Home, then Backspace.
    public var precedingChord: WindowsChord?
    public var source: Source
    /// The macOS key code this chord is physically on, so its repeats and its
    /// key-up can be matched after the modifiers have been let go.
    public var macKeyCode: UInt16
    /// Set for the six the Edit menu can also fire.
    public var operation: Operation?

    /// Whether holding the key down should keep performing the chord.
    ///
    /// Moving and selecting repeat, and so does deleting a word: holding
    /// Option-Right on a Mac walks through the text, and somebody holding it
    /// over a streamed desktop means the same thing. Copy, cut and paste do
    /// not. Ten pastes because a key was leaned on is never what was meant,
    /// and a paste that has to wait for its item cannot queue up behind
    /// itself.
    public var repeatsWhileHeld: Bool {
        // Never for a selection followed by a delete. The second press has
        // nothing left to select, and its delete would take the line break
        // instead and pull the line above into this one, over and over for as
        // long as the key was held. macOS stops at the start of the line; a
        // chord that cannot tell whether it is already there stops with it.
        if precedingChord != nil { return false }
        return switch operation {
        case .copy, .cut, .paste: false
        default: true
        }
    }

    public init(_ windowsChord: WindowsChord, source: Source,
                macKeyCode: UInt16, operation: Operation? = nil,
                precededBy precedingChord: WindowsChord? = nil) {
        self.windowsChord = windowsChord
        self.precedingChord = precedingChord
        self.source = source
        self.macKeyCode = macKeyCode
        self.operation = operation
    }

    // MARK: - Matching

    /// The chord an event is, if it is one of these.
    ///
    /// Matched on the exact logical chord, the same rule a menu key equivalent
    /// uses: Command-C is copy, Control-Command-C is not and goes to the host
    /// untouched. Caps Lock, Globe, keypad, and the left-versus-right device
    /// bits are already dropped by ``ModifierSet``, so the right Command fires
    /// what the left one does.
    ///
    /// A switch on the key code first, because this runs on every captured key
    /// event and almost none of them is an editing chord. The modifier set is
    /// only built for the keys that could be.
    public static func matching(_ event: NSEvent) -> EditingShortcut? {
        let key = event.keyCode
        switch key {
        // Clipboard, on either modifier. The Control spellings are what
        // Windows itself uses and would reach it unchanged through the
        // ordinary key path; they are claimed here anyway because paste has to
        // consult the clipboard however it was pressed, and doing that from
        // one place is what keeps the responder route and the captured route
        // from both firing.
        case 0x08: return clipboard(.copy, event)
        case 0x07: return clipboard(.cut, event)
        case 0x09: return clipboard(.paste, event)
        // Undo, redo, and select all, Command spellings only. Control-Z,
        // Control-Y and Control-A are already the Windows chords and reach
        // Windows unchanged, where holding them repeats at the host's own key
        // repeat rate rather than at this Mac's.
        case 0x06:
            return command(event, [.command], .undo)
                ?? command(event, [.command, .shift], .redo)
        case 0x10: return command(event, [.command], .redo)
        case 0x00: return command(event, [.command], .selectAll)
        // Arrows. Option is by word or paragraph, Command is to the end of the
        // line or the document, and Shift extends the selection either way.
        case 0x7B: return arrow(event, option: 0x25, command: 0x24)  // Left:  VK_LEFT, VK_HOME
        case 0x7C: return arrow(event, option: 0x27, command: 0x23)  // Right: VK_RIGHT, VK_END
        case 0x7E: return arrow(event, option: 0x26, command: 0x24,  // Up:    VK_UP, Ctrl-VK_HOME
                                commandIsControlled: true)
        case 0x7D: return arrow(event, option: 0x28, command: 0x23,  // Down:  VK_DOWN, Ctrl-VK_END
                                commandIsControlled: true)
        // Delete. Option is the word behind or ahead of the cursor, Command is
        // the rest of the line in that direction, which is what both do on a
        // Mac everywhere else.
        //
        // Windows has no single key for either Command form, so each is sent
        // the way Windows spells it: select to the boundary, then delete the
        // selection. Shift-Home then Backspace, Shift-End then Delete.
        //
        // One case does not survive the translation. With the cursor already
        // at the start of a line, Shift-Home selects nothing and the Backspace
        // that follows takes the line break instead, joining this line to the
        // one above, where macOS would do nothing at all. Nothing in the
        // protocol can say where the cursor is, so the chord cannot know. It
        // is one keystroke and one Control-Z, and the alternative is not
        // having the chord: `repeatsWhileHeld` is what keeps a held key from
        // turning that one line into all of them.
        case 0x33:
            return option(event, WindowsChord(0x08, control: true))  // VK_BACK
                ?? command(event,                                    // VK_BACK
                           WindowsChord(0x08),
                           precededBy: WindowsChord(0x24, shift: true))  // Shift-VK_HOME
        case 0x75:
            return option(event, WindowsChord(0x2E, control: true))  // VK_DELETE
                ?? command(event,                                    // VK_DELETE
                           WindowsChord(0x2E),
                           precededBy: WindowsChord(0x23, shift: true))  // Shift-VK_END
        default: return nil
        }
    }

    private static func clipboard(_ operation: Operation,
                                  _ event: NSEvent) -> EditingShortcut? {
        switch ModifierSet(event.modifierFlags) {
        case .command:
            EditingShortcut(operation.windowsChord, source: .command,
                            macKeyCode: event.keyCode, operation: operation)
        case .control:
            EditingShortcut(operation.windowsChord, source: .control,
                            macKeyCode: event.keyCode, operation: operation)
        default:
            nil
        }
    }

    private static func command(_ event: NSEvent, _ modifiers: ModifierSet,
                                _ operation: Operation) -> EditingShortcut? {
        guard ModifierSet(event.modifierFlags) == modifiers else { return nil }
        return EditingShortcut(operation.windowsChord, source: .command,
                               macKeyCode: event.keyCode, operation: operation)
    }

    private static func option(_ event: NSEvent,
                               _ chord: WindowsChord) -> EditingShortcut? {
        guard ModifierSet(event.modifierFlags) == .option else { return nil }
        return EditingShortcut(chord, source: .option, macKeyCode: event.keyCode)
    }

    /// A Command chord that is not one of the Edit menu's six, so it can only
    /// ever arrive as a captured key event.
    private static func command(_ event: NSEvent, _ chord: WindowsChord,
                                precededBy preceding: WindowsChord? = nil) -> EditingShortcut? {
        guard ModifierSet(event.modifierFlags) == .command else { return nil }
        return EditingShortcut(chord, source: .command,
                               macKeyCode: event.keyCode,
                               precededBy: preceding)
    }

    /// One arrow key's four chords.
    ///
    /// - Parameters:
    ///   - option: The Windows key Option maps to, sent with Control.
    ///   - command: The Windows key Command maps to.
    ///   - commandIsControlled: Whether the Command form also needs Control.
    ///     Beginning and end of *line* are bare Home and End; beginning and end
    ///     of *document* are the same two keys with Control.
    private static func arrow(_ event: NSEvent, option optionKey: Int16,
                              command commandKey: Int16,
                              commandIsControlled: Bool = false) -> EditingShortcut? {
        let modifiers = ModifierSet(event.modifierFlags)
        let shift = modifiers.contains(.shift)
        switch modifiers.subtracting(.shift) {
        case .option:
            return EditingShortcut(WindowsChord(optionKey, control: true, shift: shift),
                                   source: .option, macKeyCode: event.keyCode)
        case .command:
            return EditingShortcut(WindowsChord(commandKey,
                                                control: commandIsControlled,
                                                shift: shift),
                                   source: .command, macKeyCode: event.keyCode)
        default:
            return nil
        }
    }
}

// MARK: - Listing

/// The editing chords as Settings lists them, grouped the way a hand uses them.
///
/// A display table rather than the matcher above: `matching(_:)` reads key
/// codes and modifier sets, and a settings row needs keycaps and a name. Both
/// live in this file so a chord added to one is obvious in the other.
extension EditingShortcut {
    /// One chord: the keys as they are drawn, and what it does.
    public struct Listing: Sendable, Hashable {
        public var caps: [KeycapLabel]
        public var label: String

        public init(_ caps: [KeycapLabel], _ label: String) {
            self.caps = caps
            self.label = label
        }
    }

    /// A run of chords under one heading, with the note that run needs.
    public struct Family: Sendable, Hashable, Identifiable {
        public var title: String
        public var shortcuts: [Listing]
        /// What is worth knowing before pressing any of them.
        public var note: String?

        public var id: String { title }

        public init(title: String, shortcuts: [Listing], note: String? = nil) {
            self.title = title
            self.shortcuts = shortcuts
            self.note = note
        }
    }

    public static let families: [Family] = [
        Family(
            title: "Clipboard",
            shortcuts: [
                Listing([.text("\u{2318}"), .text("C")], "Copy"),
                Listing([.text("\u{2318}"), .text("X")], "Cut"),
                Listing([.text("\u{2318}"), .text("V")], "Paste"),
                Listing([.text("\u{2318}"), .text("A")], "Select all"),
                Listing([.text("\u{2318}"), .text("Z")], "Undo"),
                Listing([.text("\u{21E7}"), .text("\u{2318}"), .text("Z")], "Redo"),
            ],
            note: "Windows gets the Control spelling of each. Redo arrives as Ctrl-Y, which is what Explorer, Office and the shell take. \u{2318}Y sends it too."),
        Family(
            title: "Moving",
            shortcuts: [
                Listing([.text("\u{2325}"), .text("\u{2190}")], "Word left"),
                Listing([.text("\u{2325}"), .text("\u{2192}")], "Word right"),
                Listing([.text("\u{2318}"), .text("\u{2190}")], "Line start"),
                Listing([.text("\u{2318}"), .text("\u{2192}")], "Line end"),
                Listing([.text("\u{2318}"), .text("\u{2191}")], "Top"),
                Listing([.text("\u{2318}"), .text("\u{2193}")], "Bottom"),
            ],
            note: "Hold Shift with any of these to select instead of move."),
        Family(
            title: "Deleting",
            shortcuts: [
                Listing([.text("\u{2325}"), .text("\u{232B}")], "Word back"),
                Listing([.text("\u{2325}"), .text("\u{2326}")], "Word ahead"),
                Listing([.text("\u{2318}"), .text("\u{232B}")], "To line start"),
                Listing([.text("\u{2318}"), .text("\u{2326}")], "To line end"),
            ],
            note: "Windows has no single key for the last two, so they go as Shift-Home then Backspace, and Shift-End then Delete."),
    ]

    /// What the Command and Option spellings cost, since each one is a chord
    /// Windows no longer receives as itself.
    public static let familiesFootnote =
        "\u{2318}-arrow no longer snaps windows, \u{2325}-arrow is no longer Back and Forward, and \u{2318}A no longer opens notifications. The Control spelling of all three still reaches Windows."
}

import AppKit
import Foundation

/// The actions a chord can be bound to.
///
/// Deliberately a closed set. Every action here is something Serval itself
/// does, never something forwarded to the host: a chord that reaches Windows
/// needs no binding, it just needs capture to leave it alone.
public enum InputActionID: String, Codable, Sendable, CaseIterable, Identifiable, CodingKeyRepresentable {
    /// Hands the pointer and keyboard back to this Mac. Command-U by default.
    case releaseCapture
    /// Runs the other pointer mode over the configured one: absolute while
    /// Default is configured, relative while Absolute is. For trying the other
    /// mode against an application that is mistracking, without leaving the
    /// stream to change a setting. Pressing it again returns to the configured
    /// mode.
    ///
    /// The raw value stays `overrideToAbsolute`, the case's old name. It is the
    /// key this action is filed under in every saved bindings document, so
    /// changing it would quietly throw away the chord anybody had rebound it
    /// to.
    case overridePointerMode = "overrideToAbsolute"
    /// Exits the stream and returns to the host browser. Held, not pressed.
    case stopStream
    /// Quits Serval. Held, not pressed.
    case quitApp

    public var id: String { rawValue }

    /// What the binding editor calls it. Kept short enough to sit on one line
    /// beside a chord and two buttons; the detail goes in ``summary``.
    public var title: String {
        switch self {
        case .releaseCapture: "Release Control"
        case .overridePointerMode: "Override the pointer mode"
        case .stopStream: "Exit Stream"
        case .quitApp: "Quit Serval"
        }
    }

    /// One line saying what happens, for the row under the title.
    public var summary: String {
        switch self {
        case .releaseCapture: "Pauses input. Click or move cursor (Requires Caracal Cursor) to re-focus."
        case .overridePointerMode: "Switches to whichever mode the Pointer picker is not set to, until you press it again."
        case .stopStream: "Ends the session and goes back to the host page."
        case .quitApp: "Ends the session and quits."
        }
    }

    /// Whether the action is dangerous enough to be held rather than pressed.
    ///
    /// Action policy, not binding metadata. A binding picks the chord; it
    /// does not get to decide that leaving a stream should happen on a
    /// mistyped keystroke.
    public var isHeld: Bool {
        switch self {
        case .stopStream, .quitApp: true
        case .releaseCapture, .overridePointerMode: false
        }
    }

    /// Actions that must always have a chord.
    ///
    /// Releasing the pointer is the one thing a user cannot do any other way if
    /// capture has gone wrong, so it cannot be disabled or left unbound.
    public var canBeDisabled: Bool {
        self != .releaseCapture
    }

    /// What Serval ships with.
    public static let shippedDefaults: [InputActionID: KeyChord] = [
        // Command-U, kept from the original design and rebindable.
        .releaseCapture: KeyChord(macKeyCode: 0x20, modifiers: [.command]),
        // The editing chords are deliberately not actions here. Copy, cut,
        // paste, undo, redo, select all, and the Option- and Command-arrow
        // moves are not things Serval does; they are the chords Windows
        // already has, reached by the keys a Mac user's hands know, so they
        // are translated on the way through rather than bound. See
        // ``EditingShortcut``.
        //
        // Command-L. The chord must not exist as a menu key equivalent,
        // because AppKit matches those before the event monitor runs and the
        // menu would eat it: the Stream menu holds Command-U and Shift-Command-W,
        // Edit holds Command-V, and nothing in this app or the standard menus
        // claims Command-L. On the host side it costs Windows nothing, whose
        // lock chord is Win-L.
        .overridePointerMode: KeyChord(macKeyCode: 0x25, modifiers: [.command]),
        .stopStream: KeyChord(macKeyCode: 0x0D, modifiers: [.command]),
        .quitApp: KeyChord(macKeyCode: 0x0C, modifiers: [.command])
    ]
}

/// The four modifiers a person thinks of as modifiers.
///
/// Caps Lock, Function, keypad, and the left-versus-right device flags are not
/// here on purpose: a chord is a key plus these four and nothing else, so
/// pressing the right Shift fires the same binding as the left one.
public struct ModifierSet: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// One number, not `{"rawValue": 8}`. The synthesized conformance would
    /// wrap it, and this file is one somebody may end up reading.
    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UInt8.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let shift = ModifierSet(rawValue: 1 << 0)
    public static let control = ModifierSet(rawValue: 1 << 1)
    public static let option = ModifierSet(rawValue: 1 << 2)
    public static let command = ModifierSet(rawValue: 1 << 3)

    /// The four modifiers a chord is made of, taken from an AppKit event.
    ///
    /// Caps Lock, Function, keypad and the left-versus-right device flags are
    /// dropped, so the right Shift records and fires the same chord as the left
    /// one.
    public init(_ flags: NSEvent.ModifierFlags) {
        var modifiers: ModifierSet = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        self = modifiers
    }

    /// In the order macOS writes them in a menu: Control, Option, Shift,
    /// Command. Getting this order wrong is the tell of a hand-rolled shortcut
    /// display.
    public var symbols: String {
        var text = ""
        if contains(.control) { text += "\u{2303}" }
        if contains(.option) { text += "\u{2325}" }
        if contains(.shift) { text += "\u{21E7}" }
        if contains(.command) { text += "\u{2318}" }
        return text
    }
}

/// A key plus the exact modifiers held with it.
public struct KeyChord: Codable, Sendable, Hashable {
    /// macOS virtual key code, as `NSEvent.keyCode` reports it. Positional, so
    /// it names a physical key rather than the character it produces.
    public var macKeyCode: UInt16
    public var modifiers: ModifierSet

    public init(macKeyCode: UInt16, modifiers: ModifierSet) {
        self.macKeyCode = macKeyCode
        self.modifiers = modifiers
    }

    /// How the chord is written on screen: ⌃⌥⇧V, ⌘U.
    public var displayName: String {
        modifiers.symbols + Self.keyName(for: macKeyCode)
    }

    /// Whether a chord with no modifier at all was recorded.
    ///
    /// A bare key is legal for the host and useless as a Serval binding: it
    /// would eat that key for the whole session.
    public var hasNoModifiers: Bool { modifiers.isEmpty }

    /// The label for a physical key.
    ///
    /// Positional, like the key codes themselves, so this is the US-layout name
    /// of the key in that position rather than what it types under the user's
    /// own layout. Unknown keys report their number, which is more use than an
    /// empty string when somebody is looking at a chord that will not fire.
    public static func keyName(for macKeyCode: UInt16) -> String {
        if let name = names[macKeyCode] { return name }
        return "Key \(macKeyCode)"
    }

    private static let names: [UInt16: String] = [
        0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F",
        0x05: "G", 0x04: "H", 0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L",
        0x2E: "M", 0x2D: "N", 0x1F: "O", 0x23: "P", 0x0C: "Q", 0x0F: "R",
        0x01: "S", 0x11: "T", 0x20: "U", 0x09: "V", 0x0D: "W", 0x07: "X",
        0x10: "Y", 0x06: "Z",
        0x1D: "0", 0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5",
        0x16: "6", 0x1A: "7", 0x1C: "8", 0x19: "9",
        0x18: "=", 0x1B: "-", 0x21: "[", 0x1E: "]", 0x27: "'", 0x29: ";",
        0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2F: ".", 0x32: "`", 0x0A: "\u{00A7}",
        // Return, Tab, Space, Delete and Escape as words or as the glyph macOS
        // itself uses. Escape is spelled out: U+238B renders as a looping arrow
        // in the system font and reads as nothing at all.
        0x24: "\u{21A9}", 0x30: "\u{21E5}", 0x31: "Space", 0x33: "\u{232B}",
        0x35: "esc", 0x72: "Help", 0x73: "\u{2196}", 0x74: "\u{21DE}",
        0x75: "\u{2326}", 0x77: "\u{2198}", 0x79: "\u{21DF}",
        0x7B: "\u{2190}", 0x7C: "\u{2192}", 0x7D: "\u{2193}", 0x7E: "\u{2191}",
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6",
        0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11",
        0x6F: "F12", 0x69: "F13", 0x6B: "F14", 0x71: "F15", 0x6A: "F16",
        0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20"
    ]
}

/// What a host does with an action, when it differs from the global binding.
public enum BindingOverride: Codable, Sendable, Hashable {
    /// Use this chord instead of the global one.
    case bound(KeyChord)
    /// Remove the action for this host entirely.
    case disabled

    // Written as `{"chord": {...}}` or `{"disabled": true}`. The synthesized
    // enum conformance produces `{"bound": {"_0": {...}}}`, and `_0` in a file
    // a person might open is not worth the four lines this saves.
    private enum CodingKeys: String, CodingKey {
        case chord
        case disabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let chord = try container.decodeIfPresent(KeyChord.self, forKey: .chord) {
            self = .bound(chord)
        } else {
            self = .disabled
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bound(let chord): try container.encode(chord, forKey: .chord)
        case .disabled: try container.encode(true, forKey: .disabled)
        }
    }
}

/// One key as it should be drawn.
///
/// Most keys are a character or a short word. The Globe key is not: macOS draws
/// it as a symbol and has no character for it, so a keycap has to be told which
/// of the two it is holding.
public enum KeycapLabel: Sendable, Hashable {
    case text(String)
    /// An SF Symbol name.
    case symbol(String)
}

/// A chord macOS keeps for itself, and why.
///
/// Shown in the editor as an unbindable row rather than left to fail silently:
/// a binding that never fires because the window server ate the keystroke first
/// looks like a Serval bug, and every one of these has a reason worth reading.
public struct ReservedShortcut: Sendable, Hashable, Identifiable {
    public var title: String
    /// The SF Symbol shown beside the reserved shortcut.
    public var systemImage: String
    /// The keys as they are drawn. Not always a ``KeyChord``: Globe is not one
    /// of the four modifiers a chord is made of, so it has no chord to draw
    /// from.
    public var caps: [KeycapLabel]
    /// The chord to refuse when somebody tries to bind it, if a binding could
    /// ever express this shortcut at all.
    public var chord: KeyChord?
    public var reason: String

    public var id: String { title }

    public init(title: String, systemImage: String, caps: [KeycapLabel], chord: KeyChord?, reason: String) {
        self.title = title
        self.systemImage = systemImage
        self.caps = caps
        self.chord = chord
        self.reason = reason
    }

    /// Globe-F, Command-Tab and Command-Space.
    ///
    /// Escape is deliberately not here. It reaches Windows as Escape like any
    /// other key, so listing it as something macOS keeps was wrong; a bare
    /// Escape is still refused as a binding, by the same rule that refuses
    /// every other unmodified key.
    ///
    /// Control-Command-F is not here either. It stopped being the macOS default
    /// before the version Serval targets, so reserving it took a chord away
    /// from the host and from bindings to protect a shortcut the system no
    /// longer uses. Globe-F needs no protection from the binding editor either,
    /// since Globe cannot appear in a chord, but it is listed because it is the
    /// answer to "how do I get out of fullscreen".
    public static let all: [ReservedShortcut] = [
        ReservedShortcut(
            title: "Fullscreen",
            systemImage: "arrow.up.left.and.arrow.down.right",
            // The Globe key, drawn the way Apple's own keyboards mark it.
            caps: [.symbol("globe"), .text("F")],
            chord: nil,
            reason: "Enters/Exits fullscreen."),
        ReservedShortcut(
            title: "App switcher",
            systemImage: "macwindow.on.rectangle",
            caps: [.text("\u{2318}"), .text("Tab")],
            chord: KeyChord(macKeyCode: 0x30, modifiers: [.command]),
            reason: "Switches Mac apps. Capture is dropped and the keys go to macOS."),
        ReservedShortcut(
            title: "Spotlight",
            systemImage: "magnifyingglass",
            caps: [.text("\u{2318}"), .text("Space")],
            chord: KeyChord(macKeyCode: 0x31, modifiers: [.command]),
            reason: "Opens Spotlight over the stream. macOS takes it before Serval sees it.")
    ]

    public static func matching(_ chord: KeyChord) -> ReservedShortcut? {
        all.first { $0.chord == chord }
    }
}

/// Two actions that resolved to the same chord.
public struct BindingConflict: Sendable, Hashable, Identifiable {
    public var chord: KeyChord
    public var actions: [InputActionID]

    public var id: KeyChord { chord }

    public init(chord: KeyChord, actions: [InputActionID]) {
        self.chord = chord
        self.actions = actions
    }

    /// Names both actions, which is the whole point of reporting it.
    public var message: String {
        let names = actions.map(\.title).joined(separator: " and ")
        return "\(chord.displayName) is bound to \(names)."
    }
}

/// Why a chord cannot be assigned to an action.
public enum BindingRejection: Sendable, Hashable {
    /// macOS claims it. Carries the reason from ``ReservedShortcut``.
    case reserved(String)
    /// A key on its own, which would be eaten for the whole session.
    case needsAModifier
    /// Already in use in this scope, by the named action.
    case alreadyUsed(InputActionID)

    public var message: String {
        switch self {
        case .reserved(let reason): reason
        case .needsAModifier: "Hold at least one of Command, Control, Option or Shift. A key on its own would be taken from the game for the whole session."
        case .alreadyUsed(let action): "That is already \(action.title.lowercased())."
        }
    }
}

/// Every binding Serval has, global and per host.
///
/// Its own document rather than fields on `HostRecord`. That record
/// carries the pairing state and the pinned server certificate, and a bug in
/// binding code must not be able to reach either.
///
/// A host's map is sparse: an action that is missing inherits the global
/// binding, `.bound` replaces it, and `.disabled` removes it for that host.
public struct InputBindings: Codable, Sendable, Equatable {
    /// Bumped when the stored shape changes in a way that needs migrating.
    public var schemaVersion: Int
    /// One entry per action Serval ships. An action missing from here has no
    /// chord at all, which is what disabling globally amounts to.
    public var globalDefaults: [InputActionID: KeyChord]
    /// Keyed by `HostRecord.id`, the client-generated UUID that survives a host
    /// being renamed or moving address.
    public var hostOverrides: [UUID: [InputActionID: BindingOverride]]

    public static let currentSchemaVersion = 1

    public init(schemaVersion: Int = InputBindings.currentSchemaVersion,
                globalDefaults: [InputActionID: KeyChord] = InputActionID.shippedDefaults,
                hostOverrides: [UUID: [InputActionID: BindingOverride]] = [:]) {
        self.schemaVersion = schemaVersion
        self.globalDefaults = globalDefaults
        self.hostOverrides = hostOverrides
    }

    /// What is actually in force, for one host or globally.
    ///
    /// Pass nil for the global set. An action absent from the result has no
    /// chord in that scope.
    public func resolved(for hostID: UUID? = nil) -> [InputActionID: KeyChord] {
        var chords = globalDefaults
        guard let hostID, let overrides = hostOverrides[hostID] else { return chords }
        for (action, override) in overrides {
            switch override {
            case .bound(let chord): chords[action] = chord
            case .disabled: chords.removeValue(forKey: action)
            }
        }
        return chords
    }

    /// The action a chord fires for a host, or nil if nothing is bound to it.
    ///
    /// Sorted rather than "whichever the dictionary hands over first", because
    /// two actions can share a chord while a conflict is on screen waiting to
    /// be resolved, and an answer that changes between calls in that state is
    /// not one to build a message out of.
    public func action(for chord: KeyChord, hostID: UUID? = nil) -> InputActionID? {
        actions(for: chord, hostID: hostID).first
    }

    private func actions(for chord: KeyChord, hostID: UUID?) -> [InputActionID] {
        resolved(for: hostID)
            .filter { $0.value == chord }
            .map(\.key)
            .sorted { $0.rawValue < $1.rawValue }
    }

    /// Whether this host differs from the global set at all, which is what the
    /// editor shows next to the host's name.
    public func hasOverrides(for hostID: UUID) -> Bool {
        !(hostOverrides[hostID]?.isEmpty ?? true)
    }

    // MARK: - Editing

    /// Checks a chord before storing it, in the scope it would apply to.
    ///
    /// Conflicts resolve against the host's full effective set rather than
    /// against the global defaults alone, so a chord that is free globally but
    /// taken by a host override is still reported.
    public func rejection(for chord: KeyChord,
                          assignedTo action: InputActionID,
                          hostID: UUID? = nil) -> BindingRejection? {
        if let reserved = ReservedShortcut.matching(chord) {
            return .reserved(reserved.reason)
        }
        if chord.hasNoModifiers {
            return .needsAModifier
        }
        // Any *other* action holding the chord, not merely the first one found.
        // Asking whether the first match differs misses the case that matters:
        // a chord already shared by two actions, where the match handed back
        // can be the one being assigned and the collision goes unreported.
        if let existing = actions(for: chord, hostID: hostID).first(where: { $0 != action }) {
            return .alreadyUsed(existing)
        }
        return nil
    }

    /// Binds a chord globally. Rejections are reported rather than applied.
    @discardableResult
    public mutating func bind(_ chord: KeyChord, to action: InputActionID) -> BindingRejection? {
        if let rejection = rejection(for: chord, assignedTo: action) { return rejection }
        globalDefaults[action] = chord
        return nil
    }

    /// Binds a chord for one host, leaving every other host alone.
    @discardableResult
    public mutating func bind(_ chord: KeyChord,
                              to action: InputActionID,
                              host hostID: UUID) -> BindingRejection? {
        if let rejection = rejection(for: chord, assignedTo: action, hostID: hostID) {
            return rejection
        }
        hostOverrides[hostID, default: [:]][action] = .bound(chord)
        return nil
    }

    /// Removes an action for one host. Does nothing for an action that must
    /// always have a chord.
    public mutating func disable(_ action: InputActionID, host hostID: UUID) {
        guard action.canBeDisabled else { return }
        hostOverrides[hostID, default: [:]][action] = .disabled
    }

    /// Puts a host's action back to inheriting the global binding.
    public mutating func inherit(_ action: InputActionID, host hostID: UUID) {
        hostOverrides[hostID]?.removeValue(forKey: action)
        if hostOverrides[hostID]?.isEmpty == true {
            hostOverrides.removeValue(forKey: hostID)
        }
    }

    /// Throws every override away and restores what Serval ships with.
    public mutating func resetToDefaults() {
        globalDefaults = InputActionID.shippedDefaults
        hostOverrides = [:]
    }

    // MARK: - Conflicts

    /// Actions sharing a chord in one scope.
    ///
    /// Editing a global binding can make a host ambiguous without touching that
    /// host, which is why this is checked per scope rather than once.
    public func conflicts(for hostID: UUID? = nil) -> [BindingConflict] {
        var byChord: [KeyChord: [InputActionID]] = [:]
        for (action, chord) in resolved(for: hostID) {
            byChord[chord, default: []].append(action)
        }
        return byChord
            .filter { $0.value.count > 1 }
            .map { BindingConflict(chord: $0.key, actions: $0.value.sorted { $0.rawValue < $1.rawValue }) }
            .sorted { $0.chord.displayName < $1.chord.displayName }
    }

    /// Every conflict anywhere, with the host it belongs to. Nil means global.
    ///
    /// What the editor shows after a global edit: a chord that was free
    /// everywhere can collide with a host override that was written months ago,
    /// and nothing else would surface it.
    public func allConflicts() -> [(hostID: UUID?, conflict: BindingConflict)] {
        var found = conflicts().map { (hostID: UUID?.none, conflict: $0) }
        for hostID in hostOverrides.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            found.append(contentsOf: conflicts(for: hostID).map { (hostID: UUID?.some(hostID), conflict: $0) })
        }
        return found
    }

    // MARK: - Storage

    // `hostOverrides` is keyed by UUID, and a `Codable` dictionary whose key is
    // neither `String` nor `Int` encodes as a flat array of alternating keys
    // and values. That round-trips, and it makes the file unreadable and
    // unmergeable. Keys go through `uuidString` instead. `InputActionID`
    // handles itself, through `CodingKeyRepresentable`.
    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case globalDefaults
        case hostOverrides
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        // Decoded through `String` keys rather than `InputActionID` ones on
        // purpose. `CodingKeyRepresentable` makes the dictionary throw on the
        // first key that is not a case of the enum, and `InputBindingStore`
        // answers a throw with the shipped defaults: one retired action in the
        // file would have silently thrown away every chord the user had
        // rebound. `pasteText` is exactly that case. It shipped, it is gone
        // (the clipboard is real now, so there is nothing to bind), and its
        // key stays in every document written before this version. Unknown
        // actions are dropped one at a time and everything else survives.
        let storedGlobals = try container.decode([String: KeyChord].self, forKey: .globalDefaults)
        globalDefaults = Self.knownActions(in: storedGlobals)
        let stored = try container.decodeIfPresent(
            [String: [String: BindingOverride]].self, forKey: .hostOverrides) ?? [:]
        hostOverrides = stored.reduce(into: [:]) { result, entry in
            // A key that is not a UUID belongs to no host any more. Dropping it
            // is right: keeping it would resurrect overrides against whatever
            // host later happened to be given that id.
            guard let id = UUID(uuidString: entry.key) else { return }
            let overrides = Self.knownActions(in: entry.value)
            // A host whose only override was the retired action has no
            // overrides at all now, and an empty map would keep showing it in
            // the editor as a host that differs from the shared set.
            guard !overrides.isEmpty else { return }
            result[id] = overrides
        }
    }

    /// Drops entries filed under an action this build does not have, keeping
    /// every other entry exactly as it was stored.
    private static func knownActions<Value>(in stored: [String: Value]) -> [InputActionID: Value] {
        stored.reduce(into: [:]) { result, entry in
            guard let action = InputActionID(rawValue: entry.key) else { return }
            result[action] = entry.value
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(globalDefaults, forKey: .globalDefaults)
        let stored = hostOverrides.reduce(into: [String: [InputActionID: BindingOverride]]()) {
            $0[$1.key.uuidString] = $1.value
        }
        try container.encode(stored, forKey: .hostOverrides)
    }
}

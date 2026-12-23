import Foundation
import Testing
@testable import MoonlightCore

@Suite struct InputBindingTests {
    @Test func theShippedDefaultsCoverEveryAction() {
        // An action with no default arrives unbound and there is nothing in the
        // editor to say why it does nothing.
        for action in InputActionID.allCases {
            #expect(InputActionID.shippedDefaults[action] != nil, "\(action) ships unbound")
        }
    }

    @Test func commandUStillReleasesThePointer() {
        // The original design chose it and later work kept it, so this is a pin rather
        // than a preference.
        let chord = InputActionID.shippedDefaults[.releaseCapture]
        #expect(chord == KeyChord(macKeyCode: 0x20, modifiers: [.command]))
        #expect(chord?.displayName == "\u{2318}U")
    }

    @Test func chordsAreWrittenInMenuOrder() {
        // Control, Option, Shift, Command. Any other order is the tell of a
        // hand-rolled shortcut display.
        let chord = KeyChord(macKeyCode: 0x09, modifiers: [.command, .shift, .option, .control])
        #expect(chord.displayName == "\u{2303}\u{2325}\u{21E7}\u{2318}V")
    }

    @Test func aMissingOverrideInheritsTheGlobalBinding() {
        let host = UUID()
        let bindings = InputBindings()
        #expect(bindings.resolved(for: host)[.releaseCapture]
                == InputActionID.shippedDefaults[.releaseCapture])
    }

    @Test func aBoundOverrideReplacesAndADisabledOneRemoves() {
        let host = UUID()
        var bindings = InputBindings()
        let chord = KeyChord(macKeyCode: 0x0E, modifiers: [.control, .option])
        #expect(bindings.bind(chord, to: .overridePointerMode, host: host) == nil)
        #expect(bindings.resolved(for: host)[.overridePointerMode] == chord)
        // Other hosts are untouched.
        #expect(bindings.resolved(for: UUID())[.overridePointerMode]
                == InputActionID.shippedDefaults[.overridePointerMode])

        bindings.disable(.overridePointerMode, host: host)
        #expect(bindings.resolved(for: host)[.overridePointerMode] == nil)
        #expect(bindings.resolved()[.overridePointerMode] != nil)
    }

    @Test func inheritingClearsTheOverrideAndTheHostEntry() {
        let host = UUID()
        var bindings = InputBindings()
        bindings.disable(.overridePointerMode, host: host)
        #expect(bindings.hasOverrides(for: host))

        bindings.inherit(.overridePointerMode, host: host)
        #expect(!bindings.hasOverrides(for: host))
        #expect(bindings.hostOverrides[host] == nil)
    }

    @Test func releasingThePointerCannotBeDisabled() {
        // It is the only way back out of a capture that has gone wrong, so it
        // is not a preference.
        let host = UUID()
        var bindings = InputBindings()
        bindings.disable(.releaseCapture, host: host)
        #expect(bindings.resolved(for: host)[.releaseCapture] != nil)
        #expect(!InputActionID.releaseCapture.canBeDisabled)
    }

    @Test func commandTabIsRejectedWithItsReason() {
        var bindings = InputBindings()
        let switcher = KeyChord(macKeyCode: 0x30, modifiers: [.command])
        guard case .reserved(let reason)? = bindings.bind(switcher, to: .overridePointerMode) else {
            Issue.record("Command-Tab was accepted as a binding")
            return
        }
        // The rejection carries that shortcut's own reason rather than a
        // generic message. Compared against the source rather than against a
        // quoted string, so editing the copy does not fail this test.
        #expect(reason == ReservedShortcut.all.first { $0.title == "App switcher" }?.reason)
        #expect(!reason.isEmpty)
        #expect(bindings.resolved()[.overridePointerMode] == InputActionID.shippedDefaults[.overridePointerMode])
    }

    @Test func commandSpaceIsReservedForSpotlight() {
        var bindings = InputBindings()
        let spotlight = KeyChord(macKeyCode: 0x31, modifiers: [.command])
        guard case .reserved? = bindings.bind(spotlight, to: .overridePointerMode) else {
            Issue.record("Command-Space was accepted as a binding")
            return
        }
        #expect(ReservedShortcut.matching(spotlight)?.title == "Spotlight")
    }

    @Test func escapeIsNoLongerReserved() {
        // Escape reaches Windows as Escape, so it was never something macOS
        // kept. It is still refused as a binding, by the rule that refuses
        // every unmodified key rather than by a reserved-shortcut reason.
        var bindings = InputBindings()
        let escape = KeyChord(macKeyCode: 0x35, modifiers: [])
        #expect(ReservedShortcut.matching(escape) == nil)
        #expect(bindings.bind(escape, to: .overridePointerMode) == .needsAModifier)
    }

    @Test func controlCommandFIsNoLongerReserved() {
        // Globe-F is the macOS fullscreen shortcut on the versions Serval
        // targets. Reserving the old one cost a chord for nothing.
        var bindings = InputBindings()
        let old = KeyChord(macKeyCode: 0x03, modifiers: [.control, .command])
        #expect(ReservedShortcut.matching(old) == nil)
        #expect(bindings.bind(old, to: .overridePointerMode) == nil)
    }

    @Test func globeFIsListedButHasNoChordToRefuse() {
        // Globe is not one of the four modifiers a chord is made of, so no
        // binding can collide with it. It is listed because it is the answer to
        // getting out of fullscreen.
        let fullscreen = ReservedShortcut.all.first { $0.title == "Fullscreen" }
        #expect(fullscreen?.chord == nil)
        #expect(fullscreen?.caps == [.symbol("globe"), .text("F")])
    }

    @Test func aBareKeyIsRejected() {
        var bindings = InputBindings()
        #expect(bindings.bind(KeyChord(macKeyCode: 0x0E, modifiers: []), to: .overridePointerMode)
                == .needsAModifier)
    }

    @Test func aChordAlreadyInUseIsNamedRatherThanSilentlyMoved() {
        var bindings = InputBindings()
        let releaseChord = InputActionID.shippedDefaults[.releaseCapture]!
        #expect(bindings.bind(releaseChord, to: .overridePointerMode) == .alreadyUsed(.releaseCapture))
        // Nothing moved.
        #expect(bindings.resolved()[.releaseCapture] == releaseChord)
    }

    @Test func rebindingAnActionToItsOwnChordIsNotAConflict() {
        var bindings = InputBindings()
        let releaseChord = InputActionID.shippedDefaults[.releaseCapture]!
        #expect(bindings.bind(releaseChord, to: .releaseCapture) == nil)
    }

    @Test func conflictsResolveAgainstTheHostsFullSetNotTheGlobalOne() {
        // The trap this exists for: a chord that is free globally, taken by one
        // host's override, being handed to a second action for that same host.
        let host = UUID()
        var bindings = InputBindings()
        let chord = KeyChord(macKeyCode: 0x0E, modifiers: [.control, .option])
        #expect(bindings.bind(chord, to: .overridePointerMode, host: host) == nil)

        #expect(bindings.bind(chord, to: .stopStream) == nil)
        #expect(bindings.bind(chord, to: .stopStream, host: host) == .alreadyUsed(.overridePointerMode))
    }

    @Test func aGlobalEditCanMakeAHostAmbiguousAndItIsReported() {
        // Nothing about editing the global binding touches the host, so if this
        // is not surfaced the host quietly gets two actions on one chord.
        let host = UUID()
        var bindings = InputBindings()
        let chord = KeyChord(macKeyCode: 0x0E, modifiers: [.control, .option])
        bindings.hostOverrides[host] = [.overridePointerMode: .bound(chord)]
        bindings.globalDefaults[.stopStream] = chord

        #expect(bindings.conflicts().isEmpty)
        let conflicts = bindings.conflicts(for: host)
        #expect(conflicts.count == 1)
        #expect(conflicts.first?.actions == [.overridePointerMode, .stopStream])
        #expect(conflicts.first?.message.contains("Override the pointer mode") == true)
        #expect(conflicts.first?.message.contains("Exit Stream") == true)

        let all = bindings.allConflicts()
        #expect(all.count == 1)
        #expect(all.first?.hostID == host)
    }

    @Test func lookingUpAnActionByChordHonoursHostOverrides() {
        let host = UUID()
        var bindings = InputBindings()
        let chord = KeyChord(macKeyCode: 0x0E, modifiers: [.control, .option])
        bindings.hostOverrides[host] = [.overridePointerMode: .bound(chord)]

        #expect(bindings.action(for: chord, hostID: host) == .overridePointerMode)
        #expect(bindings.action(for: chord) == nil)
    }

    @Test func heldActionsAreTheDangerousOnes() {
        // Action policy, not binding metadata: a binding picks the chord, not
        // whether leaving a game should happen on one keystroke.
        #expect(InputActionID.stopStream.isHeld)
        #expect(InputActionID.quitApp.isHeld)
        #expect(!InputActionID.releaseCapture.isHeld)
        #expect(!InputActionID.overridePointerMode.isHeld)
    }

    @Test func everyActionKeepsAChordThroughAnyEditTheUICanMake() {
        // The escape-hatch guard. Releasing the pointer is the only way out of
        // a capture that has gone wrong, so no sequence of edits may leave it
        // without a chord.
        var bindings = InputBindings()
        let override = InputActionID.shippedDefaults[.overridePointerMode]!

        // Give the release chord the override action's default, which is the
        // state that makes restoring that default contend for it.
        bindings.globalDefaults[.overridePointerMode] = KeyChord(macKeyCode: 0x0E, modifiers: [.control])
        bindings.globalDefaults[.releaseCapture] = override
        #expect(bindings.action(for: override) == .releaseCapture)

        // Whatever the editor does here, the release chord survives.
        #expect(bindings.resolved()[.releaseCapture] != nil)
        #expect(!InputActionID.releaseCapture.canBeDisabled)
    }

    @Test func resettingRestoresWhatServalShipsWith() {
        let host = UUID()
        var bindings = InputBindings()
        bindings.globalDefaults[.overridePointerMode] = KeyChord(macKeyCode: 0x0E, modifiers: [.control])
        bindings.disable(.overridePointerMode, host: host)

        bindings.resetToDefaults()
        #expect(bindings.globalDefaults == InputActionID.shippedDefaults)
        #expect(bindings.hostOverrides.isEmpty)
    }
}

@Suite struct InputBindingStoreTests {
    @Test func theDocumentRoundTripsThroughDisk() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InputBindingStore(directory: directory)

        let host = UUID()
        var bindings = InputBindings()
        let chord = KeyChord(macKeyCode: 0x0E, modifiers: [.control, .option])
        #expect(bindings.bind(chord, to: .overridePointerMode, host: host) == nil)
        bindings.disable(.stopStream, host: host)
        try store.save(bindings)

        let loaded = store.load()
        #expect(loaded == bindings)
        #expect(loaded.resolved(for: host)[.overridePointerMode] == chord)
        #expect(loaded.resolved(for: host)[.stopStream] == nil)
    }

    @Test func theFileIsKeyedByNameRatherThanAnAlternatingArray() throws {
        // A `Codable` dictionary with a non-string key encodes as a flat array
        // of keys and values, which round-trips and is unreadable. This is the
        // guard on that.
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InputBindingStore(directory: directory)
        let host = UUID()
        var bindings = InputBindings()
        bindings.disable(.overridePointerMode, host: host)
        try store.save(bindings)

        let text = try String(contentsOf: directory.appending(path: "bindings.json"),
                              encoding: .utf8)
        #expect(text.contains("\"releaseCapture\""))
        #expect(text.contains("\"\(host.uuidString)\""))
        #expect(text.contains("\"disabled\""))
    }

    @Test func aMissingFileGivesTheDefaults() {
        let store = InputBindingStore(directory: URL.temporaryDirectory
            .appending(path: UUID().uuidString))
        #expect(store.load().globalDefaults == InputActionID.shippedDefaults)
    }

    @Test func acorruptFileGivesTheDefaultsRatherThanNoBindingsAtAll() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appending(path: "bindings.json"))

        // A user whose bindings file went bad still needs a way to release the
        // pointer.
        let store = InputBindingStore(directory: directory)
        #expect(store.load().globalDefaults == InputActionID.shippedDefaults)
    }

    @Test func anActionAddedByALaterBuildFillsInFromTheDefaults() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = InputBindingStore(directory: directory)

        var bindings = InputBindings()
        bindings.globalDefaults.removeValue(forKey: .overridePointerMode)
        try store.save(bindings)

        #expect(store.load().globalDefaults[.overridePointerMode]
                == InputActionID.shippedDefaults[.overridePointerMode])
    }

    /// The retired-action migration.
    ///
    /// `pasteText` shipped, and every bindings document written before the real
    /// clipboard existed has it. Decoding a `[InputActionID: KeyChord]` throws
    /// on the first key that is not a case of the enum, and `load()` answers a
    /// throw with the shipped defaults, so without the string-keyed decode this
    /// file would have thrown away every chord the user had rebound.
    @Test func aDocumentHoldingTheRetiredPasteActionStillLoads() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let host = UUID()
        let otherHost = UUID()
        let json = """
            {"schemaVersion":1,
             "globalDefaults":{
               "pasteText":{"macKeyCode":9,"modifiers":8},
               "releaseCapture":{"macKeyCode":14,"modifiers":2},
               "stopStream":{"macKeyCode":13,"modifiers":8}},
             "hostOverrides":{
               "\(host.uuidString)":{
                 "pasteText":{"chord":{"macKeyCode":9,"modifiers":4}},
                 "quitApp":{"disabled":true}},
               "\(otherHost.uuidString)":{
                 "pasteText":{"disabled":true}}}}
            """
        try Data(json.utf8).write(to: directory.appending(path: "bindings.json"))

        let loaded = InputBindingStore(directory: directory).load()

        // The retired key is the only thing dropped.
        #expect(InputActionID(rawValue: "pasteText") == nil)
        #expect(loaded.globalDefaults[.releaseCapture]
                == KeyChord(macKeyCode: 0x0E, modifiers: [.control]))
        #expect(loaded.globalDefaults[.stopStream]
                == KeyChord(macKeyCode: 0x0D, modifiers: [.command]))
        // An action the document never mentioned still fills in from the
        // shipped defaults, the same as any other upgrade.
        #expect(loaded.globalDefaults[.overridePointerMode]
                == InputActionID.shippedDefaults[.overridePointerMode])
        #expect(loaded.globalDefaults.count == InputActionID.allCases.count)

        // The host that had another override keeps it.
        #expect(loaded.hostOverrides[host] == [.quitApp: .disabled])
        // The host whose only override was the retired action has none now, so
        // the editor stops calling it a host with shortcuts of its own.
        #expect(loaded.hostOverrides[otherHost] == nil)
        #expect(!loaded.hasOverrides(for: otherHost))
    }

    @Test func overridesForAnUnparseableHostKeyAreDropped() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = """
            {"schemaVersion":1,"globalDefaults":{},"hostOverrides":{"not-a-uuid":{"releaseCapture":{"disabled":true}}}}
            """
        try Data(json.utf8).write(to: directory.appending(path: "bindings.json"))

        let loaded = InputBindingStore(directory: directory).load()
        #expect(loaded.hostOverrides.isEmpty)
        #expect(loaded.globalDefaults == InputActionID.shippedDefaults)
    }
}

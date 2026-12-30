import AppKit
import MoonlightCore
import SwiftUI

/// Controls: the keyboard, pointer, and controllers attached to this Mac.
///
/// The two equal columns keep related controls together: reserved and editable
/// keyboard chords on the left, per-host scope and pointing devices on the
/// right.
struct ControlsSettings: View {
    @Bindable var preferences: InputPreferences
    var model: AppModel

    /// Which host's shortcuts are being edited. Nil is the set every host
    /// inherits.
    /// Controls always opens on the shared set. Host setup is the only Settings
    /// tab that follows the host selected in the main window.
    @State private var scope: UUID?
    @State private var recording: InputActionID?
    @State private var rejection: (action: InputActionID, reason: String)?
    @State private var confirmingReset = false

    private var chords: [InputActionID: KeyChord] {
        preferences.bindings.resolved(for: scope)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Two independent columns rather than a grid. A grid aligns
                // its rows, so the short card beside a tall one left a band of
                // dead space until the next row began; each column here packs
                // its own cards and ends where its content ends.
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 16) {
                        keyboard
                        conflictNote
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 16) {
                        hosts
                        reserved
                        pointer
                        ControllerSettings()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                // Below the columns rather than inside one: sixteen chords in
                // a 244-point column wrap two to a line, and the window is wide
                // enough to show all three families side by side.
                if preferences.caracalClipboard {
                    editingShortcuts
                }
            }
            // SettingsView supplies the same scroll-content margin used by the
            // Form-based tabs, leaving this scrollbar at the window edge too.
            .padding(.vertical, 16)
        }
        .confirmationDialog("Reset every shortcut?",
                            isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset shortcuts", role: .destructive) { resetAll() }
            Button("Keep mine", role: .cancel) {}
        } message: {
            Text("Every chord goes back to what Serval ships with, and any PC with shortcuts of its own goes back to the shared set. There is no undo.")
        }
        // A host removed from the main window while its shortcuts are on
        // screen leaves no row to say "Showing", and the next chord recorded
        // would be filed under a host that no longer exists.
        .onChange(of: model.hosts.map(\.id)) { _, ids in
            guard let scope, !ids.contains(scope) else { return }
            self.scope = nil
            recording = nil
            rejection = nil
        }
    }

    // MARK: - Left column

    private var shortcutActions: [InputActionID] {
        InputActionID.allCases
    }

    /// Throws the whole binding document away, not only the scope on screen.
    ///
    /// Bottom of the Keyboard card rather than beside a single row, because
    /// the per-row buttons already mean something narrower: Default puts one
    /// global chord back, Reset puts one host action back to inheriting.
    private var resetRow: some View {
        SettingsRow(icon: "arrow.uturn.backward",
                    title: "Reset Defaults",
                    subtitle: "Every shortcut goes back to the chord Serval ships with, and any PC with shortcuts of its own gives them up.",
                    showsDivider: false) {
            Button("Reset", role: .destructive) { confirmingReset = true }
                .controlSize(.small)
        }
    }

    /// One binding row wired to this view's recording state.
    ///
    /// `title` overrides the action's own for the one row whose name depends on
    /// something outside the action: the pointer override reads "Force
    /// absolute" or "Force relative" depending on which mode is configured.
    private func bindingRow(for action: InputActionID, showsDivider: Bool,
                            title: String? = nil) -> some View {
        BindingRow(action: action,
                   title: title ?? action.title,
                   summary: action == .overridePointerMode
                       ? "Forces cursor into \(preferences.pointerMode.opposite.label.lowercased()) mode, as outlined in Settings."
                       : action.summary,
                   chord: chords[action],
                   scope: rowScope(action),
                   isRecording: recording == action,
                   rejection: rejection?.action == action ? rejection?.reason : nil,
                   showsDivider: showsDivider,
                   beginRecording: { begin(action) },
                   record: { record($0, for: action) },
                   cancelRecording: { recording = nil; rejection = nil },
                   inherit: { inherit(action) },
                   restoreDefault: { restoreDefault(action) })
    }

    private var keyboard: some View {
        SettingsCard(title: "Keyboard") {
            SettingsRow(icon: "doc.on.clipboard",
                        title: "Caracal Clipboard",
                        subtitle: InputSettingsCopy.caracalClipboard) {
                Toggle("", isOn: $preferences.caracalClipboard)
                    .labelsHidden()
            }

            SettingsRow(icon: "command",
                        title: "Require modifier for Windows key",
                        subtitle: "Allows CMD and CMD+Tab to stay with macOS") {
                Toggle("", isOn: $preferences.suppressesStartMenu)
                    .labelsHidden()
            }

            ForEach(shortcutActions, id: \.self) { action in
                bindingRow(for: action,
                           showsDivider: true,
                           title: action == .overridePointerMode
                               ? preferences.pointerMode.opposite.forceLabel
                               : nil)
            }
            resetRow
        }
    }

    // MARK: - Right column

    private var hosts: some View {
        SettingsCard(title: "Per-host config") {
            SettingsStackedRow(icon: "square.stack.3d.up",
                               title: "Every PC",
                               subtitle: "The shared shortcuts",
                               showsDivider: !model.hosts.isEmpty) {
                selectButton(for: nil)
            }
            ForEach(Array(model.hosts.enumerated()), id: \.element.id) { index, host in
                SettingsStackedRow(icon: "desktopcomputer",
                                   title: host.name,
                                   subtitle: preferences.bindings.hasOverrides(for: host.id)
                                       ? "Has its own shortcuts"
                                       : "Using the usual ones",
                                   showsDivider: index < model.hosts.count - 1) {
                    selectButton(for: host.id)
                }
            }
        }
    }

    private var pointer: some View {
        SettingsCard(title: "Mouse & trackpad") {
            PointerSettings(preferences: preferences, model: model)
        }
    }

    private func selectButton(for hostID: UUID?) -> some View {
        Group {
            if scope == hostID {
                Text("Showing")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            } else {
                Button("Switch") {
                    scope = hostID
                    recording = nil
                    rejection = nil
                }
                .controlSize(.small)
            }
        }
    }

    private var reserved: some View {
        SettingsCard(title: "Reserved") {
            ForEach(Array(ReservedShortcut.all.enumerated()), id: \.element.id) { index, item in
                SettingsStackedRow(icon: item.systemImage,
                                   title: item.title,
                                   subtitle: item.reason,
                                   showsDivider: index < ReservedShortcut.all.count - 1) {
                    WrappingHStack(spacing: 4, lineSpacing: 4, alignment: .trailing) {
                        ForEach(item.caps, id: \.self) { Keycap(label: $0) }
                    }
                    .frame(width: 74, alignment: .trailing)
                }
            }
        }
    }

    /// Every Mac editing chord Caracal Clipboard translates, its own pane
    /// across the window and only while the switch is on.
    ///
    /// Chips rather than one row per chord. Sixteen stacked rows would be a
    /// card taller than the window, and none of these needs a row of its own:
    /// the keys and two words are the whole shortcut.
    private var editingShortcuts: some View {
        SettingsCard(title: "Editing shortcuts",
                     footer: EditingShortcut.familiesFootnote) {
            SettingsRow(icon: "text.cursor",
                        title: "Mac chords Windows understands",
                        subtitle: "Caracal Clipboard is on, so these arrive at the PC as the chords Windows itself uses.")

            HStack(alignment: .top, spacing: 18) {
                ForEach(EditingShortcut.families) { family in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(family.title.uppercased())
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .tracking(0.6)
                        WrappingHStack(spacing: 8, lineSpacing: 6) {
                            ForEach(family.shortcuts, id: \.self) { EditingShortcutChip(shortcut: $0) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let note = family.note {
                            Text(note)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
        }
    }

    @ViewBuilder
    private var conflictNote: some View {
        let conflicts = preferences.bindings.conflicts(for: scope)
        if !conflicts.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(conflicts) { conflict in
                    Label(conflict.message, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.servalWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.servalWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - Editing

    private func rowScope(_ action: InputActionID) -> BindingRow.Scope {
        guard let scope else {
            return .global(isChanged: preferences.bindings.globalDefaults[action]
                           != InputActionID.shippedDefaults[action])
        }
        return preferences.bindings.hostOverrides[scope]?[action] == nil
            ? .hostInheriting
            : .hostOverridden
    }

    private func begin(_ action: InputActionID) {
        recording = action
        rejection = nil
    }

    private func record(_ chord: KeyChord, for action: InputActionID) {
        let result: BindingRejection?
        if let scope {
            result = preferences.bindings.bind(chord, to: action, host: scope)
        } else {
            result = preferences.bindings.bind(chord, to: action)
        }
        if let result {
            // Named before anything is saved, and the recorder stays open so
            // the next attempt does not need another click.
            rejection = (action, result.message)
        } else {
            recording = nil
            rejection = nil
        }
    }

    private func inherit(_ action: InputActionID) {
        guard let scope else { return }
        preferences.bindings.inherit(action, host: scope)
    }

    /// Mutating `preferences.bindings` in place is what every other edit here
    /// does, so the rows redraw from the new document and `InputPreferences`
    /// saves it, the same as recording a chord.
    private func resetAll() {
        preferences.bindings.resetToDefaults()
        // A recorder left open belongs to a row that no longer shows what it
        // did, and the next keypress would be written into it.
        recording = nil
        rejection = nil
    }

    private func restoreDefault(_ action: InputActionID) {
        guard scope == nil, let shipped = InputActionID.shippedDefaults[action] else { return }
        // Whatever holds the shipped chord gives it up, or the restore would be
        // refused as a conflict against a binding the user cannot see from here.
        //
        // A swap, not a removal. Removing it can leave an action with no chord
        // at all, and if that action is releasing the pointer there is then no
        // way out of capture until the next launch refills it from the shipped
        // defaults. The holder takes the chord this action is vacating.
        if let holder = preferences.bindings.action(for: shipped), holder != action {
            let vacated = preferences.bindings.globalDefaults[action]
            if let vacated, vacated != shipped {
                preferences.bindings.globalDefaults[holder] = vacated
            } else if holder.canBeDisabled {
                preferences.bindings.globalDefaults.removeValue(forKey: holder)
            } else {
                // The holder must always have a chord and there is none to give
                // it. Leave both alone rather than stranding it.
                return
            }
        }
        preferences.bindings.globalDefaults[action] = shipped
    }
}

/// One editing chord: its keys, then what it does.
///
/// Kept on one line by `fixedSize`, so `WrappingHStack` moves a whole chord to
/// the next line rather than parting the keys from their name.
private struct EditingShortcutChip: View {
    let shortcut: EditingShortcut.Listing

    var body: some View {
        HStack(spacing: 3) {
            ForEach(shortcut.caps, id: \.self) { Keycap(label: $0) }
            Text(shortcut.label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }
}

/// One action, its chord as keycaps, and the buttons that change it.
private struct BindingRow: View {
    /// What the row is editing, which decides which buttons it has.
    enum Scope: Equatable {
        /// The set every host inherits. `isChanged` is whether it has moved off
        /// the chord Serval ships with.
        case global(isChanged: Bool)
        /// One host, following the global chord.
        case hostInheriting
        /// One host, with a chord or a switched-off action of its own.
        case hostOverridden
    }

    let action: InputActionID
    /// Usually `action.title`; overridden for the pointer override, whose name
    /// depends on the configured pointer mode.
    let title: String
    /// Usually `action.summary`; overridden when the pointer mode determines
    /// which temporary mode this chord forces.
    let summary: String
    let chord: KeyChord?
    let scope: Scope
    let isRecording: Bool
    let rejection: String?
    let showsDivider: Bool
    var beginRecording: () -> Void
    var record: (KeyChord) -> Void
    var cancelRecording: () -> Void
    var inherit: () -> Void
    var restoreDefault: () -> Void

    /// The most horizontal room a chord may take before its keycaps wrap.
    /// Short chords use only the room they need instead of leaving an empty
    /// fixed-width gap between the summary and the shortcut.
    private static let maximumChordWidth: CGFloat = 96

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 11) {
                Image(systemName: Self.icon(for: action))
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text(title)
                        if action.isHeld {
                            Text("hold")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(rejection ?? summary)
                        .font(.callout)
                        .foregroundStyle(rejection == nil ? Color.secondary : .servalWarning)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 4) {
                        Spacer()
                        if isRecording {
                            ChordRecorder(onRecord: record)
                                .frame(width: Self.maximumChordWidth, height: 24)
                            Button("Cancel", action: cancelRecording)
                                .controlSize(.small)
                                .fixedSize()
                        } else {
                            KeycapGroup(chord: chord)
                                .frame(maxWidth: Self.maximumChordWidth, alignment: .trailing)
                            Button("Change", action: beginRecording)
                                .controlSize(.small)
                                .fixedSize()
                            secondaryButton
                                .fixedSize()
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            if showsDivider {
                Divider().opacity(0.5)
            }
        }
    }

    @ViewBuilder
    private var secondaryButton: some View {
        switch scope {
        case .global(let isChanged):
            if isChanged {
                Button("Default", action: restoreDefault).controlSize(.small)
            }
        case .hostInheriting:
            // Nothing. A per-host "switch this shortcut off entirely" button
            // was here and is not a thing anyone wants: the answer to not
            // liking a chord is a different chord.
            EmptyView()
        case .hostOverridden:
            Button("Reset", action: inherit).controlSize(.small)
        }
    }

    private static func icon(for action: InputActionID) -> String {
        switch action {
        case .releaseCapture: "lock.rectangle.dashed"
        case .overridePointerMode: "pointer.arrow.rays"
        case .stopStream: "rectangle.portrait.and.arrow.right"
        case .quitApp: "power"
        }
    }
}

/// Reads one chord straight from the keyboard.
///
/// An `NSView` rather than anything SwiftUI offers, because this has to see a
/// key event before AppKit matches menu key equivalents. Command-Q typed into a
/// SwiftUI focus target quits the app; typed into a view that owns
/// `performKeyEquivalent` it is a chord like any other, which is the whole
/// point of a recorder.
private struct ChordRecorder: NSViewRepresentable {
    var onRecord: (KeyChord) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = RecorderView()
        view.onRecord = onRecord
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? RecorderView)?.onRecord = onRecord
    }

    final class RecorderView: NSView {
        var onRecord: ((KeyChord) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        /// Claims every chord before the menu bar can act on it. Returning true
        /// is what stops Command-Q from quitting while somebody is binding it.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return false }
            report(event)
            return true
        }

        override func keyDown(with event: NSEvent) {
            report(event)
        }

        /// Modifiers on their own are not a chord.
        override func flagsChanged(with event: NSEvent) {}

        /// Escape cancels a recorder everywhere else on this Mac, and it is
        /// reserved for the host anyway, so it is never recorded.
        private func report(_ event: NSEvent) {
            guard event.keyCode != 0x35 else { return }
            onRecord?(KeyChord(macKeyCode: event.keyCode,
                               modifiers: ModifierSet(event.modifierFlags)))
        }

        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1),
                                    xRadius: 5, yRadius: 5)
            NSColor(Color.accentColor).withAlphaComponent(0.16).setFill()
            path.fill()
            NSColor(Color.accentColor).setStroke()
            path.stroke()

            let text = "Press a chord" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                                  y: (bounds.height - size.height) / 2),
                      withAttributes: attributes)
        }
    }
}

/// The pointer picker, and the trackpad gestures beside it.
///
/// Two independent controls: picking a pointer mode does not move the gestures.
private struct PointerSettings: View {
    @Bindable var preferences: InputPreferences
    var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(icon: "interface.window.and.pointer.arrow",
                        title: "Caracal Cursor",
                        subtitle: InputSettingsCopy.caracalCursor) {
                Toggle("", isOn: $preferences.caracalCursor)
                    .labelsHidden()
                    .onChange(of: preferences.caracalCursor) { _, enabled in
                        model.activeStream?.setCaracalCursorEnabled(enabled)
                    }
            }

            HStack(alignment: .center, spacing: 11) {
                Image(systemName: "pointer.arrow.rays")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 7) {
                    Picker("", selection: $preferences.pointerMode) {
                        ForEach(PointerMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text(preferences.pointerMode.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().opacity(0.5)

            HStack(alignment: .center, spacing: 11) {
                Image(systemName: "hand.draw")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 7) {
                    Text("Two fingers")

                    Picker("", selection: $preferences.gestureMapping) {
                        ForEach(TrackpadGestureMapping.allCases) { mapping in
                            Text(mapping.label).tag(mapping)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }
}

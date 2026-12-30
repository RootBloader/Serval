import MoonlightCore
import Observation
import SwiftUI

/// Host setup: the PC's own configuration, edited from this Mac.
///
/// Rows render from the schema the host serves, not from a list compiled in
/// here, so a host can add a setting without a Serval release. The tab is
/// honest about whether no host is selected, pairing is required, or a Caracal
/// host is ready to edit over the paired channel.
struct HostSetupSettings: View {
    var model: AppModel

    var body: some View {
        // One edit session per host. The tab follows the host selected in the
        // main window, and `HostSetupModel.load` rebases staged edits onto the
        // document it fetches. One model shared across a selection change
        // keeps host A's unapplied settings for host B: an edit whose base
        // matches B's value stays in the Apply bar and Apply writes it to B,
        // and the rest come up as conflicts against a change nobody made on
        // B. The identity gives each host a fresh model, so staged edits,
        // notices and the paired-device list start empty.
        HostSetupContent(model: model)
            .id(model.selectedHostID)
    }
}

private struct HostSetupContent: View {
    var model: AppModel
    @State private var setup = HostSetupModel()

    var body: some View {
        Group {
            switch setup.phase {
            case .noHost:
                HostSetupEmptyState(
                    icon: "pc",
                    title: "No host selected",
                    text: "This tab configures the PC itself: what it streams, how it encodes, who may connect. Select a host in the main window and its settings appear here. Serval's own per-stream choices stay in the Stream tab.")
            case .unpaired(let name):
                HostSetupEmptyState(
                    icon: "link.badge.plus",
                    title: "\(name) is not paired",
                    text: "Host settings travel over the same certificate-authenticated channel the stream uses, so pairing comes first. Pair from the main window, then come back.")
            case .loading(let name):
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Asking \(name) for its settings")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let name, let message):
                HostSetupEmptyState(icon: "wifi.exclamationmark",
                                    title: "\(name) did not answer", text: message) {
                    Button("Try again") { Task { await setup.load(model: model) } }
                }
            case .caracal(let host):
                CaracalConfigView(model: model, setup: setup, host: host)
            }
        }
        .task {
            await setup.load(model: model)
        }
    }
}

/// One shape for every not-editable state, so the tab reads the same way
/// whichever reason put it there.
private struct HostSetupEmptyState<Extra: View>: View {
    var icon: String
    var title: String
    var text: String
    @ViewBuilder var extra: Extra

    init(icon: String, title: String, text: String,
         @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.icon = icon
        self.title = title
        self.text = text
        self.extra = extra()
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 34))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.title3.weight(.medium))
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 430)
                .fixedSize(horizontal: false, vertical: true)
            extra
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

// MARK: - Caracal, editable

/// The editable tab body: the simple rows, the advanced sections, and
/// the apply bar with its guards.
private struct CaracalConfigView: View {
    var model: AppModel
    @Bindable var setup: HostSetupModel
    let host: HostRecord
    @State private var advancedShown = false
    @State private var expandedEncoderSections: Set<String> = []

    private static let encoderSectionIDs: Set<String> = [
        "encoder", "encoder_nvenc", "encoder_qsv", "encoder_amd"
    ]

    var body: some View {
        Form {
            banners

            if let document = setup.editor?.document {
                Section {
                    ForEach(simpleKeys(in: document), id: \.name) { key in
                        ConfigRowView(setup: setup, model: model, host: host, key: key)
                    }
                } header: {
                    Text("Host")
                } footer: {
                    SettingsFooter("These cover most setups. Everything else the host serves is under Advanced.")
                }

                PairedDevicesSection(model: model, host: host)

                Section {
                    Toggle("Advanced host setup", isOn: $advancedShown)
                        .toggleStyle(.switch)
                    Text("Every setting the host's schema serves, grouped the way its own settings page groups them. Each row says when a change lands: immediately, at the next stream, or after the host restarts.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if advancedShown {
                    // Commands sit above the settings they undo the damage
                    // from: somebody opens Advanced because the host is in a
                    // state they want out of, and the way out should not be
                    // fourteen sections down.
                    let commands = HostConfigPresentation.actionKeys(in: document)
                    if !commands.isEmpty {
                        Section("Commands") {
                            ForEach(commands, id: \.name) { key in
                                ConfigRowView(setup: setup, model: model, host: host, key: key)
                            }
                        }
                    }

                    ForEach(HostConfigPresentation.sections(
                        for: document,
                        excluding: Set(HostConfigPresentation.simpleKeys))) { section in
                        if Self.encoderSectionIDs.contains(section.id) {
                            Section {
                                let isExpanded = expandedEncoderSections.contains(section.id)

                                Button {
                                    withAnimation {
                                        toggleEncoderSection(section.id)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                            .frame(width: 12)
                                            .accessibilityHidden(true)
                                        Text(section.title)
                                            .font(.body.weight(.medium))
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                                .accessibilityHint(isExpanded
                                                   ? "Hides this section"
                                                   : "Shows this section")

                                if expandedEncoderSections.contains(section.id) {
                                    configRows(section.keys)
                                }
                            }
                        } else {
                            Section(section.title) {
                                configRows(section.keys)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            if setup.hasPendingWork {
                ApplyBar(model: model, setup: setup, host: host)
            }
        }
        .sheet(item: $setup.hazardPrompt) { prompt in
            HazardConfirmSheet(setup: setup, model: model, host: host, prompt: prompt)
        }
    }

    private func simpleKeys(in document: HostConfigDocument) -> [HostConfigKey] {
        HostConfigPresentation.simpleKeys.compactMap { document.key(named: $0) }
    }

    @ViewBuilder
    private func configRows(_ keys: [HostConfigKey]) -> some View {
        ForEach(keys, id: \.name) { key in
            ConfigRowView(setup: setup, model: model, host: host, key: key)
        }
    }

    private func toggleEncoderSection(_ id: String) {
        if !expandedEncoderSections.insert(id).inserted {
            expandedEncoderSections.remove(id)
        }
    }

    @ViewBuilder private var banners: some View {
        if !setup.pendingRestartKeys.isEmpty {
            Section {
                Label(
                    setup.pendingRestartKeys.count == 1
                    ? "1 change takes effect when the host restarts."
                    : "\(setup.pendingRestartKeys.count) changes take effect when the host restarts.",
                    systemImage: "clock.arrow.circlepath")
                Text("The host keeps streaming on its current settings until then. Restart Caracal on the PC when you're ready.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        if let note = setup.staleNote {
            Section {
                Label(note, systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.servalWarning)
            }
        }

        if let failure = setup.applyFailure {
            Section {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.servalWarning)
            }
        }

        if let summary = setup.lastApplySummary {
            Section {
                Label(summary, systemImage: "checkmark.circle")
            }
        }

        if !setup.revertRecords.isEmpty {
            Section {
                ForEach(setup.revertRecords, id: \.key) { record in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(HostConfigCopy.label(for: record.key)) was \(record.oldValue ?? "its default")")
                            Text(record.note)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("Revert") {
                            Task { await setup.revert(record, model: model, host: host) }
                        }
                        Button("Keep the change") {
                            setup.dismissRevert(record, host: host)
                        }
                    }
                }
            } header: {
                Text("Revert recent changes")
            }
        }
    }
}

/// One schema row: label, explanation, effect badge, tags, the control its
/// type calls for, and any error or conflict sitting on it.
private struct ConfigRowView: View {
    @Bindable var setup: HostSetupModel
    /// Carried for action rows alone: `runAction` posts on the host's own
    /// client, which the model vends. An ordinary row never touches either.
    var model: AppModel
    let host: HostRecord
    let key: HostConfigKey

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(HostConfigCopy.label(for: key.name))
                if let badge = key.effect.badge {
                    TagView(text: badge, tint: .secondary)
                }
                if key.isReadOnly {
                    TagView(text: HostConfigCopy.hostOnlyTag, tint: .servalWarning)
                }
                if key.deprecated {
                    TagView(text: HostConfigCopy.deprecatedTag, tint: .servalWarning)
                }
                if setup.isEdited(key.name) {
                    TagView(text: "edited", tint: Color.accentColor)
                }
                if let note = setup.bucketNotes[key.name] {
                    TagView(text: note, tint: .servalReady)
                }
                Spacer(minLength: 12)
                control
            }

            if let explanation {
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = setup.rowErrors[key.name] {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.servalError)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let conflict = setup.conflict(for: key.name) {
                ConflictRow(setup: setup, conflict: conflict)
            }
        }
        .padding(.vertical, 2)
    }

    private var explanation: String? {
        if key.name == "virtual_display_mode" {
            return setup.headlessIsOn ? HostConfigCopy.headlessOn : HostConfigCopy.headlessOff
        }
        var text = HostConfigCopy.explanation(for: key.name)
        if key.name == "output_name", setup.outputNameDisabledByHeadless {
            text = HostConfigCopy.outputNameDisabledWhileHeadless
        }
        return text
    }

    @ViewBuilder private var control: some View {
        // Before the editable test, which an action deliberately fails: it has
        // no stored value to edit, so `isEditable` says no and the read-only
        // branch below would print its empty display value as if it were one.
        // A command row is a button, and pressing it is the whole row.
        if key.isAction {
            Button(HostConfigCopy.actionButtonTitle) {
                Task { await setup.runAction(key, model: model, host: host) }
            }
            // An action posts on the same route Apply does, so letting one run
            // mid-apply would put two writes on the same version token and the
            // second would come back stale.
            .disabled(setup.isApplying)
        } else if !HostConfigPresentation.isEditable(key) {
            Text(setup.displayValue(for: key))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 260, alignment: .trailing)
        } else if key.name == "virtual_display_mode" {
            Toggle("", isOn: setup.headlessBinding())
                .toggleStyle(.switch)
                .labelsHidden()
        } else {
            switch key.type {
            case .bool:
                Toggle("", isOn: setup.boolBinding(for: key))
                    .toggleStyle(.switch)
                    .labelsHidden()
            case .choice:
                choicePicker(options: key.values ?? [])
            case .dynamicChoice:
                dynamicPicker
            case .action:
                // Unreachable: the `isAction` branch above claims these before
                // the editable test. Spelled out rather than folded into a
                // `default` so that a key type added to the schema breaks this
                // switch and gets a rendering decision of its own.
                EmptyView()
            case .int, .double, .string, .path, .stringList, .intMap, .json:
                TextField("", text: setup.textBinding(for: key),
                          prompt: Text(setup.fieldPrompt(for: key)))
                    .textFieldStyle(.roundedBorder)
                    .font(key.type == .intMap || key.type == .json
                          ? .system(size: 11, design: .monospaced) : .body)
                    .frame(width: fieldWidth)
                    .multilineTextAlignment(.trailing)
                    .disabled(key.name == "output_name" && setup.outputNameDisabledByHeadless)
            case .unknown:
                Text(setup.displayValue(for: key))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var fieldWidth: CGFloat {
        switch key.type {
        case .int, .double: 90
        default: 220
        }
    }

    @ViewBuilder private func choicePicker(options: [String]) -> some View {
        let binding = setup.choiceBinding(for: key)
        if options.count <= 3, key.defaultValue != nil {
            Picker("", selection: binding) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        } else {
            Picker("", selection: binding) {
                if key.defaultValue == nil {
                    Text("Automatic").tag("")
                }
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    @ViewBuilder private var dynamicPicker: some View {
        let binding = setup.choiceBinding(for: key)
        Picker("", selection: binding) {
            Text("Automatic").tag("")
            ForEach(setup.dynamicOptions(for: key), id: \.value) { option in
                Text(option.label).tag(option.value)
            }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(key.name == "output_name" && setup.outputNameDisabledByHeadless)
    }
}

/// Both values of a conflicted key, for the user to settle. Never merged
/// silently: the host's write already won, and re-asserting the local edit
/// is a deliberate act.
private struct ConflictRow: View {
    @Bindable var setup: HostSetupModel
    let conflict: HostConfigConflict

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Someone else set this to \(conflict.hostValue ?? "its default") while you had \(conflict.pendingValue.editableText.isEmpty ? "its default" : conflict.pendingValue.editableText) staged.")
                .font(.callout)
                .foregroundStyle(.servalWarning)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Keep mine") { setup.keepMine(conflict) }
                    .controlSize(.small)
                Button("Take the host's") { setup.takeHosts(conflict) }
                    .controlSize(.small)
            }
        }
    }
}

/// A little capsule tag, the same shape the settings rows use for "held".
private struct TagView: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
            .foregroundStyle(tint)
    }
}

// MARK: - The apply bar

/// The pending-edit count and one standard Apply control. Its title names the
/// extra operation when the dirty set contains a restart-class key.
private struct ApplyBar: View {
    var model: AppModel
    @Bindable var setup: HostSetupModel
    let host: HostRecord

    var body: some View {
        HStack(spacing: 10) {
            Text(setup.dirtySummary)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Discard") { setup.discardEdits() }
                .disabled(setup.isApplying)
            Button(setup.dirtyIncludesRestartKeys ? "Apply and Restart" : "Apply") {
                let shouldRestart = setup.dirtyIncludesRestartKeys
                Task {
                    await setup.apply(model: model, host: host,
                                      restartAfterWrite: shouldRestart)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(setup.isApplying)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - The hazard sheet

/// The confirm step for lockout keys, presented once per Apply that carries
/// any. Endpoint movers and identity paths want the new value retyped;
/// encryption modes confirm with a sentence naming what mode 2 refuses.
private struct HazardConfirmSheet: View {
    @Bindable var setup: HostSetupModel
    var model: AppModel
    let host: HostRecord
    let prompt: HostSetupModel.HazardPrompt
    @State private var retyped: [String: String] = [:]

    private var allRetypesMatch: Bool {
        prompt.items.allSatisfy { item in
            !item.requiresRetype || retyped[item.key] == item.stagedText
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("These changes can lock this Mac out")
                .font(.title3.weight(.semibold))

            ForEach(prompt.items, id: \.key) { item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(HostConfigCopy.label(for: item.key)).fontWeight(.medium)
                        Text("\(item.oldText) to \(item.stagedText.isEmpty ? "its default" : item.stagedText)")
                            .foregroundStyle(.secondary)
                    }
                    Text(item.consequence)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if item.requiresRetype {
                        TextField("Retype the new value to confirm",
                                  text: Binding(get: { retyped[item.key] ?? "" },
                                                set: { retyped[item.key] = $0 }))
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 320)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { setup.hazardPrompt = nil }
                Button(prompt.restartAfterWrite ? "Apply and Restart" : "Write it") {
                    setup.hazardPrompt = nil
                    Task {
                        await setup.apply(model: model, host: host,
                                          restartAfterWrite: prompt.restartAfterWrite,
                                          bypassGuards: true)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!allRetypesMatch)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

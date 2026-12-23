import Foundation
import MoonlightCore
import Observation
import SwiftUI

/// A hazard write that went through, kept so it can be undone from where it
/// was made. `oldValue` is the raw file value the edit was based on; nil
/// means the key was absent, and the revert writes null to put it back that
/// way.
struct HostRevertRecord: Codable, Equatable {
    enum Kind: String, Codable {
        /// `address_family`, `external_ip`. Restart-class, so the
        /// old endpoint keeps answering until the host restarts.
        case endpoint
        /// `pkey`, `cert`, `credentials_file`.
        case identity
    }

    var key: String
    var oldValue: String?
    var writtenAt: Date
    var kind: Kind

    var note: String {
        switch kind {
        case .endpoint:
            "The old endpoint answers until the host restarts, so reverting from here still works."
        case .identity:
            "If the host stops trusting paired devices after its restart, this puts the old path back while the channel still answers."
        }
    }
}

/// The Host setup tab's state: which of the three states the tab is in, the
/// edit session over a Caracal document, and the apply flow with its guards.
///
/// The write rules live in `HostConfigEditor` (Core, tested against the
/// fixture); this class wires them to the network and the controls.
@MainActor
@Observable
final class HostSetupModel {
    enum Phase {
        case noHost
        case unpaired(String)
        case loading(String)
        case caracal(HostRecord)
        case failed(String, String)
    }

    struct HazardPrompt: Identifiable {
        let id = UUID()
        var items: [HazardItem]
        var restartAfterWrite: Bool
    }

    struct HazardItem {
        var key: String
        var oldText: String
        var stagedText: String
        var consequence: String
        var requiresRetype: Bool
    }

    private(set) var phase: Phase = .noHost
    private(set) var editor: HostConfigEditor?
    private(set) var rowErrors: [String: String] = [:]
    private(set) var conflicts: [HostConfigConflict] = []
    private(set) var staleNote: String?
    private(set) var applyFailure: String?
    private(set) var lastApplySummary: String?
    /// Keys the host has confirmed as waiting on a restart, union across
    /// applies. Feeds the standing banner when a write was applied without
    /// asking the host to restart, or when that restart request failed.
    private(set) var pendingRestartKeys: Set<String> = []
    private(set) var isApplying = false
    var hazardPrompt: HazardPrompt?
    private(set) var revertRecords: [HostRevertRecord] = []
    /// Per-row notes from the last write's response buckets. The buckets are
    /// trusted over the schema: a live-declared key the host could not apply
    /// mid-session comes back in pending_stream, and the row says so.
    private(set) var bucketNotes: [String: String] = [:]

    /// The host `editor` was loaded for. Edits are staged against one host's
    /// document, so a load for another host starts from nothing.
    private var editorHostID: UUID?

    /// Keys being written back to their old value right now, so the apply
    /// path clears their revert records instead of minting new ones.
    private var revertingKeys: Set<String> = []
    private let defaults = UserDefaults.standard

    var hasPendingWork: Bool {
        editor?.isDirty ?? false
    }

    var dirtySummary: String {
        let count = editor?.edits.count ?? 0
        return count == 1 ? "1 setting changed" : "\(count) settings changed"
    }

    /// Whether the Apply button also asks Caracal to restart: any dirty key
    /// whose schema effect is restart-class.
    var dirtyIncludesRestartKeys: Bool {
        guard let editor else { return false }
        return editor.edits.keys.contains { name in
            editor.document.key(named: name)?.effect == .restart
        }
    }

    // MARK: - Loading

    func load(model: AppModel) async {
        bucketNotes = [:]
        guard let host = model.selectedHost else {
            phase = .noHost
            editor = nil
            editorHostID = nil
            return
        }
        guard host.pairState == .paired, host.pinnedServerCertDER != nil else {
            phase = .unpaired(host.name)
            editor = nil
            editorHostID = nil
            return
        }
        if editorHostID != host.id {
            // The editor, its conflicts and its row errors describe the
            // previous host's document. Rebasing that host's unapplied edits
            // onto this one's would put them up for Apply here.
            editor = nil
            conflicts = []
            rowErrors = [:]
            pendingRestartKeys = []
            staleNote = nil
            applyFailure = nil
            lastApplySummary = nil
            hazardPrompt = nil
            editorHostID = host.id
        }
        if editor == nil {
            phase = .loading(host.name)
        }
        revertRecords = loadReverts(host: host)
        let client = model.client(for: host)
        do {
            let document = try await client.hostConfig()
            guard !Task.isCancelled else { return }
            // A fresh load with edits pending (window reopened mid-edit)
            // keeps them by rebasing, the same path a stale write takes.
            if var current = editor, current.isDirty {
                conflicts = current.rebase(onto: document)
                editor = current
            } else {
                editor = HostConfigEditor(document: document)
                conflicts = []
            }
            phase = .caracal(host)
            // A successful paired fetch is what clears the identity-path
            // revert offers; the endpoint ones stay until acted on.
            if revertRecords.contains(where: { $0.kind == .identity }) {
                revertRecords.removeAll { $0.kind == .identity }
                saveReverts(host: host)
            }
        } catch {
            guard !Task.isCancelled else { return }
            // A host the browser already knows is down needs no second
            // opinion, and asking for one would sit through another 10-second
            // timeout before the tab said anything. The refresh loop keeps
            // that verdict current, so it is worth trusting here.
            if case .unreachable = model.status(for: host) {
                phase = .failed(host.name, AppModel.describe(error, host: host))
                return
            }
            // Ask through the model's ordinary serverinfo refresh instead of
            // creating a second reachability verdict here. The sidebar and
            // this page then move together, and the refresh's transition-only
            // logging prevents a failed host from repeating the same line on
            // every poll.
            await model.refresh(host)
            guard !Task.isCancelled else { return }
            phase = .failed(host.name, AppModel.describe(error, host: host))
        }
    }

    // MARK: - Row state

    func isEdited(_ name: String) -> Bool {
        editor?.edits[name] != nil
    }

    func conflict(for name: String) -> HostConfigConflict? {
        conflicts.first { $0.key == name }
    }

    func displayValue(for key: HostConfigKey) -> String {
        guard let editor else { return "" }
        if let pending = editor.pendingValue(for: key.name) {
            return pending == .null ? "Default" : pending.editableText
        }
        return HostConfigPresentation.displayValue(for: key, in: editor.document)
    }

    /// What an empty field means, said in its placeholder.
    func fieldPrompt(for key: HostConfigKey) -> String {
        baselineText(for: key).isEmpty ? "Automatic" : ""
    }

    // MARK: - Bindings

    func boolBinding(for key: HostConfigKey) -> Binding<Bool> {
        Binding(
            get: { self.effectiveBool(for: key) },
            set: { newValue in
                withAnimation(.easeInOut(duration: 0.16)) {
                    if newValue == self.baselineBool(for: key) {
                        self.editor?.discard(key.name)
                    } else {
                        self.editor?.set(key.name, to: .bool(newValue))
                    }
                }
            })
    }

    func textBinding(for key: HostConfigKey) -> Binding<String> {
        Binding(
            get: {
                guard let pending = self.editor?.pendingValue(for: key.name) else {
                    return self.baselineText(for: key)
                }
                return pending == .null ? "" : pending.editableText
            },
            set: { text in
                self.rowErrors[key.name] = nil
                if text == self.baselineText(for: key) {
                    self.editor?.discard(key.name)
                } else {
                    self.editor?.set(key.name, to: .string(text))
                }
            })
    }

    func choiceBinding(for key: HostConfigKey) -> Binding<String> {
        Binding(
            get: {
                guard let pending = self.editor?.pendingValue(for: key.name) else {
                    return self.baselineText(for: key)
                }
                return pending == .null ? "" : pending.editableText
            },
            set: { selection in
                withAnimation(.easeInOut(duration: 0.16)) {
                    if selection == self.baselineText(for: key) {
                        self.editor?.discard(key.name)
                    } else if selection.isEmpty {
                        // The Automatic entry: remove the key, back to the
                        // host-computed value.
                        self.editor?.reset(key.name)
                    } else {
                        self.editor?.set(key.name, to: .string(selection))
                    }
                }
            })
    }

    /// The Headless toggle over `virtual_display_mode`: on writes
    /// `per_client`, off writes `disabled`. `virtual_display_layout` is left
    /// alone at its `exclusive` default.
    func headlessBinding() -> Binding<Bool> {
        Binding(
            get: { self.headlessIsOn },
            set: { on in
                guard let key = self.editor?.document.key(named: "virtual_display_mode") else { return }
                withAnimation(.easeInOut(duration: 0.16)) {
                    let target = on ? "per_client" : "disabled"
                    if target == self.baselineText(for: key) {
                        self.editor?.discard(key.name)
                    } else {
                        self.editor?.set(key.name, to: .string(target))
                    }
                }
            })
    }

    var headlessIsOn: Bool {
        guard let editor, let key = editor.document.key(named: "virtual_display_mode") else {
            return false
        }
        let effective: String
        if let pending = editor.pendingValue(for: key.name) {
            effective = pending == .null ? (key.defaultValue?.editableText ?? "per_client")
                : pending.editableText
        } else {
            effective = editor.document.values[key.name]
                ?? key.defaultValue?.editableText ?? "per_client"
        }
        return effective != "disabled"
    }

    /// `output_name` is only read while Headless is off.
    var outputNameDisabledByHeadless: Bool {
        editor?.document.key(named: "virtual_display_mode") != nil && headlessIsOn
    }

    func dynamicOptions(for key: HostConfigKey) -> [(value: String, label: String)] {
        guard let enums = editor?.document.enums else { return [] }
        switch key.enumSource {
        case "displays":
            return enums.displays.map { ($0.outputName, "\($0.friendlyName) (\($0.outputName))") }
        case "gamepads":
            return enums.gamepads.map { ($0, $0) }
        default:
            return []
        }
    }

    private func baselineText(for key: HostConfigKey) -> String {
        guard let editor else { return "" }
        return editor.document.values[key.name] ?? key.defaultValue?.editableText ?? ""
    }

    private func baselineBool(for key: HostConfigKey) -> Bool {
        guard let editor else { return false }
        if let raw = editor.document.values[key.name], let parsed = Self.bool(fromRaw: raw) {
            return parsed
        }
        if case .bool(let fallback)? = key.defaultValue {
            return fallback
        }
        return false
    }

    private func effectiveBool(for key: HostConfigKey) -> Bool {
        if case .bool(let pending)? = editor?.pendingValue(for: key.name) {
            return pending
        }
        return baselineBool(for: key)
    }

    /// The spellings config files actually contain.
    private static func bool(fromRaw raw: String) -> Bool? {
        switch raw.lowercased() {
        case "true", "on", "enabled", "1": true
        case "false", "off", "disabled", "0": false
        default: nil
        }
    }

    // MARK: - Conflicts

    /// Re-asserts the local edit after seeing the host's value. A deliberate
    /// act, which is the only way an overwrite happens.
    func keepMine(_ conflict: HostConfigConflict) {
        editor?.set(conflict.key, to: conflict.pendingValue)
        conflicts.removeAll { $0.key == conflict.key }
    }

    func takeHosts(_ conflict: HostConfigConflict) {
        conflicts.removeAll { $0.key == conflict.key }
    }

    func discardEdits() {
        editor?.discardAll()
        rowErrors = [:]
    }

    // MARK: - Apply

    func apply(model: AppModel, host: HostRecord, restartAfterWrite: Bool = false,
               bypassGuards: Bool = false) async {
        guard !isApplying else { return }
        // A revert marks its key in `revertingKeys` so `recordReverts` clears
        // the record instead of filing a new one. The mark must not outlive
        // this attempt: an abort (parse failure, cancelled hazard prompt, a
        // body that would not build) used to leave it set, and the next
        // ordinary write of that key then deleted its revert record instead
        // of keeping the original way back. The guard above is the one exit
        // this defer must not cover, because it fires while another apply,
        // possibly the revert that set the mark, is still running.
        defer { revertingKeys = [] }
        guard editor?.isDirty == true else { return }
        applyFailure = nil
        lastApplySummary = nil
        bucketNotes = [:]

        // Text stages as text; the wire wants typed values, checked against
        // the schema's ranges. Any failure keeps the whole set local.
        rowErrors = [:]
        typeStagedText()
        guard rowErrors.isEmpty else { return }

        // The lockout keys confirm before anything is sent. The sheet's
        // confirm re-enters with the guards already satisfied.
        if !bypassGuards {
            let items = hazardItems()
            if !items.isEmpty {
                hazardPrompt = HazardPrompt(items: items,
                                            restartAfterWrite: restartAfterWrite)
                return
            }
        }

        guard let staged = editor, let body = try? staged.postBody() else { return }
        isApplying = true
        defer { isApplying = false }
        let client = model.client(for: host)
        do {
            switch try await client.postHostConfig(body: body) {
            case .written(let reply):
                recordReverts(host: host)
                let restartKeysIfRequestFails = pendingRestartKeys.union(reply.pendingRestart)
                if restartAfterWrite {
                    // The host accepted the write and the next request is the
                    // restart itself. Remove the standing restart notice now;
                    // putting it on screen during that request makes an
                    // automatic restart look like work the user still owes.
                    pendingRestartKeys.removeAll()
                } else {
                    pendingRestartKeys.formUnion(reply.pendingRestart)
                }
                lastApplySummary = restartAfterWrite
                    ? Self.restartingSummary(of: reply)
                    : Self.summary(of: reply)
                bucketNotes = [:]
                for key in reply.applied { bucketNotes[key] = "applied" }
                for key in reply.pendingStream { bucketNotes[key] = "at the next stream" }
                if !restartAfterWrite {
                    for key in reply.pendingRestart {
                        bucketNotes[key] = "when the host restarts"
                    }
                }
                editor?.adopt(reply)
                staleNote = nil
                if restartAfterWrite {
                    do {
                        try await client.restartHost()
                    } catch {
                        pendingRestartKeys.formUnion(restartKeysIfRequestFails)
                        for key in reply.pendingRestart {
                            bucketNotes[key] = "when the host restarts"
                        }
                        lastApplySummary = Self.summary(of: reply)
                        applyFailure = "The settings were written, but Caracal did not restart. "
                            + AppModel.describe(error, host: host)
                    }
                } else {
                    // Refetch for the canonical raw values the host wrote; the
                    // token already matches, so nothing is at risk.
                    if let fresh = try? await client.hostConfig() {
                        editor?.reload(fresh)
                    }
                }
            case .stale:
                staleNote = "Settings changed on the host, reloading."
                let fresh = try await client.hostConfig()
                if var current = editor {
                    conflicts = current.rebase(onto: fresh)
                    editor = current
                }
            case .rejected(let rejections):
                for rejection in rejections {
                    if let key = rejection.key {
                        rowErrors[key] = rejection.message
                    }
                }
                let general = rejections.filter { $0.key == nil }.map(\.message)
                applyFailure = general.isEmpty
                    ? "The host refused the write, so nothing changed. Fix the rows marked below."
                    : "The host refused the write, so nothing changed. \(general.joined(separator: " "))"
            }
        } catch {
            applyFailure = AppModel.describe(error, host: host)
        }
    }

    /// Converts staged text into the JSON the key's type wants. Bool and
    /// choice edits stage typed already; text fields stage strings.
    private func typeStagedText() {
        guard let editor else { return }
        for (name, edit) in editor.edits {
            guard let key = editor.document.key(named: name),
                  case .string(let text) = edit.value else { continue }
            switch key.type {
            case .int, .double, .intMap, .json, .stringList:
                switch HostConfigFieldParsing.parse(text, for: key) {
                case .value(let typed):
                    self.editor?.set(name, to: typed)
                case .invalid(let reason):
                    rowErrors[name] = reason
                }
            case .string, .path, .choice, .dynamicChoice:
                // The host treats empty string as remove; stage it as the
                // null it means so a cleared field reads as a reset.
                if text.isEmpty {
                    self.editor?.set(name, to: .null)
                }
            case .bool, .action, .unknown:
                break
            }
        }
    }

    // MARK: - Commands

    /// Runs an action key: one POST carrying that key alone, on the same
    /// route a setting write uses. Staged edits stay staged and unsent,
    /// because this button is not Apply, and the count in the apply bar never
    /// moves: an action never enters the dirty set at all.
    func runAction(_ key: HostConfigKey, model: AppModel, host: HostRecord) async {
        guard !isApplying, let staged = editor,
              let body = try? staged.commandBody(for: key.name) else { return }
        let label = HostConfigCopy.label(for: key.name)
        applyFailure = nil
        lastApplySummary = nil
        bucketNotes = [:]
        rowErrors[key.name] = nil
        isApplying = true
        defer { isApplying = false }
        let client = model.client(for: host)
        do {
            switch try await client.postHostConfig(body: body) {
            case .written(let reply):
                editor?.adoptCommandVersion(reply)
                staleNote = nil
                bucketNotes[key.name] = "done"
                lastApplySummary = "\(label): done."
                // Running a command can move what the host reports, so take
                // the fresh document. Only with nothing staged: a reload
                // drops pending edits, and the user's unapplied work is not
                // this button's to throw away.
                if editor?.isDirty == false, let fresh = try? await client.hostConfig() {
                    editor?.reload(fresh)
                }
            case .stale:
                // Nothing ran. The token moved under this write, so refetch
                // and let the user press it again against the new one.
                staleNote = "Settings changed on the host, so \(label) did not run. Try it again."
                if let fresh = try? await client.hostConfig() {
                    if var current = editor, current.isDirty {
                        conflicts = current.rebase(onto: fresh)
                        editor = current
                    } else {
                        editor?.reload(fresh)
                    }
                }
            case .rejected(let rejections):
                let messages = rejections.map(\.message).joined(separator: " ")
                applyFailure = messages.isEmpty
                    ? "The host refused to run \(label), so nothing changed."
                    : "The host refused to run \(label), so nothing changed. \(messages)"
            }
        } catch {
            applyFailure = AppModel.describe(error, host: host)
        }
    }

    private func hazardItems() -> [HazardItem] {
        guard let editor else { return [] }
        return editor.edits.keys.sorted().compactMap { name in
            guard let key = editor.document.key(named: name),
                  let hazard = HostConfigPresentation.hazard(for: key) else { return nil }
            let staged = editor.pendingValue(for: name) ?? .null
            return HazardItem(
                key: name,
                oldText: editor.edits[name]?.basedOn
                    ?? HostConfigPresentation.displayValue(for: key, in: editor.document),
                stagedText: staged == .null ? "" : staged.editableText,
                consequence: Self.consequence(for: hazard),
                requiresRetype: HostConfigPresentation.requiresRetype(hazard))
        }
    }

    private static func consequence(for hazard: HostConfigHazard) -> String {
        switch hazard {
        case .endpointMover:
            "This moves the address every paired device connects to. It lands when the host restarts; until then the old endpoint answers, and a revert stays one click away in this tab."
        case .identityPath:
            "This changes what the host's identity is read from. A wrong path here means paired devices stop trusting the host after its restart, and fixing it then takes the PC itself."
        case .encryptionMode:
            "Mode 2 refuses clients that can't encrypt. A value that locks your other devices out shows up on their next stream and changes back from this same row."
        case .unknownLockout:
            "The host marks this setting as able to lock paired devices out."
        }
    }

    private static func summary(of reply: HostConfigWriteReply) -> String {
        var parts: [String] = []
        if !reply.applied.isEmpty {
            parts.append("\(reply.applied.count) applied now")
        }
        if !reply.pendingStream.isEmpty {
            parts.append("\(reply.pendingStream.count) at the next stream")
        }
        if !reply.pendingRestart.isEmpty {
            parts.append("\(reply.pendingRestart.count) after the host restarts")
        }
        guard !parts.isEmpty else { return "Written." }
        return "Written: " + parts.joined(separator: ", ") + "."
    }

    /// The top-line receipt while an automatic restart is in flight. Restart
    /// keys are deliberately absent: the restart request is already handling
    /// them. Next-stream work remains visible because restarting the host does
    /// not start a stream.
    private static func restartingSummary(of reply: HostConfigWriteReply) -> String {
        var parts: [String] = []
        if !reply.applied.isEmpty {
            parts.append("\(reply.applied.count) applied now")
        }
        if !reply.pendingStream.isEmpty {
            parts.append("\(reply.pendingStream.count) at the next stream")
        }
        let receipt = parts.isEmpty
            ? "Written."
            : "Written: " + parts.joined(separator: ", ") + "."
        return receipt + " Caracal is restarting."
    }

    // MARK: - Confirm-and-revert

    /// Files a revert record for each hazard key that just went through,
    /// using the value the edit was based on as the way back. A key being
    /// reverted right now clears its record instead.
    private func recordReverts(host: HostRecord) {
        guard let editor else { return }
        for (name, edit) in editor.edits {
            guard let key = editor.document.key(named: name),
                  let hazard = HostConfigPresentation.hazard(for: key) else { continue }
            let kind: HostRevertRecord.Kind
            switch hazard {
            case .endpointMover: kind = .endpoint
            case .identityPath: kind = .identity
            case .encryptionMode, .unknownLockout: continue
            }
            if revertingKeys.contains(name) {
                revertRecords.removeAll { $0.key == name }
            } else if !revertRecords.contains(where: { $0.key == name }) {
                // The first write's base is the true pre-change value; a
                // second write of the same key keeps the original way back.
                revertRecords.append(HostRevertRecord(key: name, oldValue: edit.basedOn,
                                                      writtenAt: .now, kind: kind))
            }
        }
        saveReverts(host: host)
    }

    /// Stages the old value back and applies it, skipping the confirm: the
    /// confirm protected the change, and this is the undo it promised.
    func revert(_ record: HostRevertRecord, model: AppModel, host: HostRecord) async {
        guard let editor, let key = editor.document.key(named: record.key) else { return }
        if let oldValue = record.oldValue {
            switch HostConfigFieldParsing.parse(oldValue, for: key) {
            case .value(let typed):
                self.editor?.set(record.key, to: typed)
            case .invalid:
                self.editor?.set(record.key, to: .string(oldValue))
            }
        } else {
            self.editor?.reset(record.key)
        }
        revertingKeys.insert(record.key)
        await apply(model: model, host: host, bypassGuards: true)
        // Usually a no-op: apply clears the whole set on exit. It still holds
        // the key when apply bailed on its in-flight guard, and that running
        // apply must not see a mark it never asked for.
        revertingKeys.remove(record.key)
        saveReverts(host: host)
    }

    func dismissRevert(_ record: HostRevertRecord, host: HostRecord) {
        revertRecords.removeAll { $0.key == record.key }
        saveReverts(host: host)
    }

    /// Revert records survive relaunches: a bad endpoint write matters most
    /// after everything else has been closed and reopened.
    private func revertStoreKey(_ host: HostRecord) -> String {
        "hostSetup.revert.\(host.id.uuidString)"
    }

    private func loadReverts(host: HostRecord) -> [HostRevertRecord] {
        guard let data = defaults.data(forKey: revertStoreKey(host)),
              let records = try? JSONDecoder().decode([HostRevertRecord].self, from: data) else {
            return []
        }
        return records
    }

    private func saveReverts(host: HostRecord) {
        if revertRecords.isEmpty {
            defaults.removeObject(forKey: revertStoreKey(host))
        } else if let data = try? JSONEncoder().encode(revertRecords) {
            defaults.set(data, forKey: revertStoreKey(host))
        }
    }
}

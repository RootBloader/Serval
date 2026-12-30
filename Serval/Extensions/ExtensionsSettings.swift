import AppKit
import MoonlightCore
import ServiceManagement
import SwiftUI
import os

/// Extensions: the optional privileged pieces Serval can install to remove a
/// problem the sandbox cannot touch on its own.
///
/// One entry today, WiFi Fastlane. Built as a list so a later extension (Game
/// Mode) drops in as another row without reworking the tab. Each extension names
/// itself, says in plain language what it does and what it costs, shows its live
/// state, and offers the one action that state calls for.
struct ExtensionsSettings: View {
    @Bindable var input: InputPreferences

    @State private var fastlane = FastlaneStatus()
    @State private var crate = CrateDriveStatus()

    var body: some View {
        Form {
            Section {
                WiFiFastlaneRow(status: fastlane)
                CrateDriveRow(status: crate,
                              clipboardOn: input.caracalClipboard)
                CrateRateRow(preferences: input)
            } header: {
                Text("Extensions")
            } footer: {
                note("Optional helpers for features macOS doesn't allow inside the app. Streaming works without them.")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            fastlane.refresh()
            crate.refresh()
        }
        // The switch that actually enables the helper lives in System Settings,
        // so a change made there while this tab is open has to be read back when
        // the app returns to the front rather than guessed at.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            fastlane.refresh()
            crate.refresh()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// WiFi Fastlane as one row: the explanation, the live status, and the action
/// the status calls for.
private struct WiFiFastlaneRow: View {
    @Bindable var status: FastlaneStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 11) {
            Image(systemName: "wifi")
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("WiFi FastLane")
                        StatusPill(state: status.state)
                    }
                    Text("Reserves Wi-Fi for streaming to prevent AirDrop, AirPlay, Sidecar and Continuity from causing stutter. Those services pause during wireless streams.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(status.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let error = status.lastError {
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(.servalError)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 10)
                    actionButtons
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch status.state {
        case .notInstalled:
            Button("Install") { status.install() }
                .buttonStyle(.borderedProminent)
        case .needsApproval:
            Button("Open System Settings") { status.openSystemSettings() }
                .buttonStyle(.borderedProminent)
            Button("Remove") { status.uninstall() }
                .disabled(status.isRemoving)
        case .enabled:
            Button("Manage") { status.openSystemSettings() }
            Button("Remove") { status.uninstall() }
                .disabled(status.isRemoving)
        case .notResponding:
            // Remove leads because re-registering is the one repair the app can
            // perform. Manage stays beside it because the System Settings switch
            // being off is the other thing that lands here.
            Button("Remove") { status.uninstall() }
                .buttonStyle(.borderedProminent)
                .disabled(status.isRemoving)
            Button("Manage") { status.openSystemSettings() }
        }
    }
}

/// The Crate drive as one row: what it does, whether it is on, and the one
/// action that can change that.
///
/// There is no toggle, for the same reason WiFi FastLane has none: the switch
/// lives in System Settings and a second one here would only disagree with it.
private struct CrateDriveRow: View {
    @Bindable var status: CrateDriveStatus
    /// Crate moves its files over the clipboard channel, so the Caracal
    /// Clipboard switch in Controls is a dependency and not a neighbour. An
    /// installed, enabled extension with that switch off transfers nothing,
    /// which is worth saying in the pill rather than leaving as "On".
    let clipboardOn: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 11) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Caracal Crate")
                        CrateStatusPill(state: status.state,
                                        clipboardOn: clipboardOn)
                    }
                    Text("Lets Finder copy and paste files between this Mac and the PC. File data transfers only when pasted, and Finder shows the transfer's progress. Requires Caracal Clipboard to operate.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(status.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 10)
                    switch status.state {
                    case .enabled:
                        Button("Manage") {
                            status.openSystemSettings()
                        }
                    case .notEnabled, .notInstalled:
                        Button("Open System Settings") {
                            status.openSystemSettings()
                        }
                        .buttonStyle(.borderedProminent)
                    case .otherCopy(let app):
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([app])
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// Limits background Crate transfers so they leave bandwidth for video.
private struct CrateRateRow: View {
    @Bindable var preferences: InputPreferences

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 11) {
            Image(systemName: "speedometer")
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Transfer speed limit")
                        Spacer(minLength: 10)
                        Text(readout)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text("The most Crate will use for copying files, in each direction. A copy shares the link with the stream, so a lower number keeps video smooth while a large folder moves.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Stepped in fives, so the slider lands on a number somebody
                // can repeat rather than 237 Mbps.
                Slider(value: Binding(get: { Double(preferences.crateRateMbps) },
                                      set: { preferences.crateRateMbps = Int($0.rounded()) }),
                       in: Double(InputPreferences.crateRateRange.lowerBound)
                         ... Double(InputPreferences.crateRateRange.upperBound),
                       step: 5) {
                    Text("Transfer speed limit")
                } minimumValueLabel: {
                    Text("\(InputPreferences.crateRateRange.lowerBound)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Text("Off")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .labelsHidden()
            }
        }
        .padding(.vertical, 4)
    }

    private var readout: String {
        preferences.crateCeilingMbps == 0
            ? "No limit"
            : "\(preferences.crateRateMbps) Mbps"
    }
}

private struct CrateStatusPill: View {
    let state: CrateDriveStatus.State
    let clipboardOn: Bool

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    /// Clipboard-off only rewrites the enabled case. The others name a
    /// blocker of their own and each has its own button under it, so replacing
    /// one with "Not ready" would hide the thing to fix first.
    private var readyForClipboard: Bool { clipboardOn || state != .enabled }

    private var label: String {
        guard readyForClipboard else { return "Not ready" }
        switch state {
        case .notEnabled: return "Not enabled"
        case .notInstalled: return "Not installed"
        case .otherCopy: return "Wrong copy"
        case .enabled: return "On"
        }
    }

    private var color: Color {
        guard readyForClipboard else { return .servalWarning }
        switch state {
        case .notEnabled: return .secondary
        case .notInstalled, .otherCopy: return .servalWarning
        case .enabled: return .servalReady
        }
    }
}

/// The little colored capsule that names the state at a glance.
private struct StatusPill: View {
    let state: FastlaneStatus.State

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch state {
        case .notInstalled: "Not installed"
        case .needsApproval: "Needs approval"
        case .enabled: "On"
        case .notResponding: "Not responding"
        }
    }

    /// Error rather than warning for `notResponding`. Warning is the approval step,
    /// which is one switch away from working and is the user's move to make.
    /// This one is broken and there is nothing waiting on them.
    private var color: Color {
        switch state {
        case .notInstalled: .secondary
        case .needsApproval: .servalWarning
        case .enabled: .servalReady
        case .notResponding: .servalError
        }
    }
}

/// The Fastlane daemon's state, driven by `SMAppService`.
///
/// The one on/off control is the switch in System Settings, Login Items and
/// Extensions, which is why there is no toggle here: an in-app switch that
/// fought the system one would only lie about which was in charge. This reads
/// `SMAppService.Status`, registers on Install, and opens the System Settings
/// pane for approval and for turning the helper off.
@MainActor
@Observable
final class FastlaneStatus {
    enum State {
        /// No daemon registered yet. Install registers it.
        case notInstalled
        /// Registered, waiting for the user to approve it in System Settings.
        case needsApproval
        /// Registered, approved, and the helper answered.
        case enabled
        /// Registered and approved, and the helper does not answer. Streams get
        /// nothing; the radio stays shared exactly as if FastLane were off.
        case notResponding
    }

    private(set) var state: State = .notInstalled
    private(set) var lastError: String?
    private(set) var isRemoving = false
    /// Discards the answer from a probe that a newer pass has overtaken, so an
    /// Install or a Remove landing mid-probe is not undone by it.
    private var probeGeneration = 0
    /// Keeps `FAST-016` to one line per transition into `notResponding`.
    private var hasReportedUnreachable = false

    private var service: SMAppService {
        SMAppService.daemon(plistName: WiFiFastlane.daemonPlistName)
    }


    /// A line under the description that says what the state means for the user.
    var detail: String {
        switch state {
        case .notInstalled:
            "Not installed. Install it, then allow Serval in System Settings."
        case .needsApproval:
            "Installed. Turn on Serval under Allow in the Background."
        case .enabled:
            "Ready. FastLane runs only during Wi-Fi streams."
        case .notResponding:
            """
            Installed and approved, but the helper isn't answering, so Wi-Fi \
            streams share the radio as if FastLane were off. Try Remove, then \
            Install. If it lands back here, the FAST codes in serval.log name \
            what failed.
            """
        }
    }

    /// Re-reads the registration now and asks the helper about itself after.
    func refresh() {
        readRegistration()
        Task { @MainActor [weak self] in await self?.confirmReachable() }
    }

    /// One full pass, awaited. Internal so the extension-status intent can get
    /// the real answer before it builds its sentence; the view keeps using
    /// ``refresh()``.
    func reload() async {
        readRegistration()
        await confirmReachable()
    }

    /// The half that cannot become async: `install` and `unregister` both read
    /// `state` on the line after they call this, to decide whether a throw was
    /// overtaken by the registration succeeding anyway.
    private func readRegistration() {
        probeGeneration &+= 1
        state = Self.map(service.status)
    }

    /// Downgrades `.enabled` to `.notResponding` when the helper does not
    /// answer.
    ///
    /// `SMAppService.Status` is a registry lookup. It says a record exists and
    /// was approved, and it keeps saying that for a daemon launchd refuses to
    /// spawn, which is how this row showed a green "On" through 257 failed
    /// spawns and four Wi-Fi streams that suppressed nothing. Every other state
    /// is already honest, so this is the only one worth a round trip.
    private func confirmReachable() async {
        let generation = probeGeneration
        guard state == .enabled else { return }
        let answered = await AWDLSuppression.shared.probe()
        // A newer pass, an Install, or a Remove has since moved the row on.
        // That state is the current one and this answer is about a question
        // nobody is asking any more.
        guard generation == probeGeneration, state == .enabled else { return }
        guard !answered else {
            hasReportedUnreachable = false
            return
        }
        state = .notResponding
        // One line per transition. The tab probes on every appear and every app
        // activation, and a helper that is down stays down, so logging each poll
        // would push the stream's own FAST lines out of the file.
        guard !hasReportedUnreachable else { return }
        hasReportedUnreachable = true
        ServalLog.failure(.fastlaneHelperUnreachable, """
            WiFi FastLane reads enabled but the helper did not answer a probe; \
            Wi-Fi streams are not suppressing awdl0
            """)
    }

    private static func map(_ status: SMAppService.Status) -> State {
        switch status {
        case .enabled: .enabled
        case .requiresApproval: .needsApproval
        // `.notRegistered` and `.notFound` both mean nothing to manage yet;
        // Install is the action for either.
        case .notRegistered, .notFound: .notInstalled
        @unknown default: .notInstalled
        }
    }

    /// Registers the daemon. macOS then shows it in Login Items and Extensions
    /// waiting for approval, which is the `needsApproval` state Install lands in.
    ///
    /// What `register()` throws is not what happened. On the first Install it
    /// fails with `SMAppServiceErrorDomain 1`, "Operation not permitted", while
    /// having registered the daemon anyway and queued the app for approval;
    /// Apple DTS documents the same sequence and the same workaround, which is
    /// to approve the app (developer.apple.com/forums/thread/761249). After
    /// that error `sfltool dumpbtm` holds the daemon record as
    /// `[enabled, allowed]` with the app record above it
    /// `[disabled, allowed] (pending authorization)`. So the throw is read for
    /// what the status says afterwards rather than taken at its word, and a
    /// registration that reached "needs approval" or "on" reports neither an
    /// error nor a failure it did not have.
    func install() {
        lastError = nil
        var thrown: NSError?
        do {
            try service.register()
            ServalLog.event(.fastlaneRegistered, "registered the WiFi Fastlane daemon")
        } catch {
            thrown = error as NSError
        }
        refresh()
        guard let thrown else { return }
        // Already-registered is success from the user's point of view, and so
        // is any throw the status has since overtaken.
        if thrown.code == kSMErrorAlreadyRegistered || state != .notInstalled {
            ServalLog.event(.fastlaneRegisterOvertaken, """
                register threw \(thrown.domain) \(thrown.code) \
                but the service reads \(String(describing: self.state)); \
                treating it as registered
                """)
            return
        }
        lastError = Self.describe(thrown)
        ServalLog.failure(.fastlaneRegisterFailed, "WiFi Fastlane register failed: \(String(describing: thrown))")
    }

    /// Unregisters the daemon.
    ///
    /// The System Settings switch is not this. Turning it off disables the
    /// helper and leaves it registered, and deleting the app removes the files
    /// and leaves the record for macOS to reap whenever it gets to it, so
    /// neither one is a way to take back the decision to install. This is the
    /// only call that ends the registration, and it is reversible: Install
    /// puts it back.
    ///
    /// Read the same way as `install`. `unregister()` reports on its own terms
    /// and the status is what says whether the daemon is gone, so a throw the
    /// status has overtaken is logged rather than shown.
    func uninstall() {
        guard !isRemoving else { return }
        lastError = nil
        isRemoving = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isRemoving = false }

            // Removing the daemon while it owns awdl0 could kill the one process
            // able to bring the interface back. Restore first.
            var safe = await AWDLSuppression.shared.restore()
            if !safe {
                // An unconfirmed restore was treated as "awdl0 may be down" and
                // Remove refused. That inference is wrong in the case where
                // somebody most needs Remove: a helper launchd never spawned
                // never took awdl0 down, so there is nothing to strand, and yet
                // every call to it fails and pins Remove shut for the whole
                // launch. The tab was telling people to Remove and Install while
                // Remove refused to run.
                //
                // So ask the interface instead of the helper. `awdl0` up is the
                // condition the guard actually cares about, it is true whether
                // the helper is healthy or was never alive, and it needs no
                // reply from a process that may not exist.
                safe = AWDLSuppression.isAWDLUp() == true
            }
            guard safe else {
                self.lastError = """
                    awdl0 is still down and the helper didn't confirm bringing it back, so \
                    WiFi FastLane wasn't removed: removing it now would leave AirDrop, AirPlay \
                    and Continuity off. Quit Serval and reopen it, which hands awdl0 back on \
                    the helper's next launch, then try Remove.
                    """
                return
            }
            self.unregister()
        }
    }

    private func unregister() {
        var thrown: NSError?
        do {
            try service.unregister()
            ServalLog.event(.fastlaneUnregistered, "unregistered the WiFi Fastlane daemon")
        } catch {
            thrown = error as NSError
        }
        refresh()
        guard let thrown else { return }
        if state == .notInstalled {
            ServalLog.event(.fastlaneUnregisterOvertaken, """
                unregister threw \(thrown.domain) \(thrown.code) \
                but the service is gone; treating it as removed
                """)
            return
        }
        lastError = "macOS would not remove the helper: \(thrown.localizedDescription) "
            + "(\(thrown.domain) \(thrown.code)). It stays installed and keeps working."
        ServalLog.failure(.fastlaneUnregisterFailed, "WiFi Fastlane unregister failed: \(String(describing: thrown))")
    }

    /// What a genuinely failed registration says: one the status did not
    /// overtake, so nothing is installed and nothing is pending.
    ///
    /// The domain and code go in the sentence on purpose. `SMAppServiceErrorDomain 1`
    /// is macOS refusing on its own terms rather than the daemon failing to
    /// start, and those two have nothing in common to fix; without the number
    /// the message was "Operation not permitted" and no way to tell which.
    private static func describe(_ error: NSError) -> String {
        "macOS refused to register the helper: \(error.localizedDescription) "
            + "(\(error.domain) \(error.code)). Streaming still works; Wi-Fi keeps sharing "
            + "the radio with AirDrop and Continuity, which is what WiFi FastLane was going to stop."
    }

    /// Opens System Settings to Login Items and Extensions, where the helper is
    /// approved and turned on or off.
    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

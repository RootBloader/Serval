import AppKit
import MoonlightCore
import SwiftUI

/// One translucent canvas for the selected PC. The host identity and its
/// current state stay in one place; the content below changes with the state.
struct HostDetailView: View {
    @Bindable var model: AppModel
    @Bindable private var inputPreferences = InputPreferences.shared
    @Bindable private var streamPreferences = StreamPreferences.shared
    /// Jumpstart asks the host for a nonce before the save panel opens, so the
    /// button is up to one request timeout of busy on a host that has just
    /// gone away.
    @State private var jumpstartBusy = false

    /// The two extensions macOS can switch off behind the app's back. Their
    /// state is app-wide, but this view is where somebody looks when a
    /// feature is quietly not working, so the offline badge lives here.
    @State private var crateStatus = CrateDriveStatus()
    @State private var fastlaneStatus = FastlaneStatus()
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// None while a stream closes: the window is resizing then, & drawing two
    /// cards at once costs it frames.
    private var motion: Animation? {
        model.endingHostID == nil && model.activeStream == nil
            ? HostListMotion.animation(reduceMotion: reduceMotion) : nil
    }

    /// Fastlane's `.notInstalled` is not offline: nothing was asked for.
    /// `.needsApproval` is a helper somebody installed that macOS is holding,
    /// and `.notResponding` is one that was installed, approved, and does not
    /// run. That last one is the case this badge exists for: nothing on screen
    /// looks wrong, and Wi-Fi streams are quietly getting no suppression.
    private var extensionsOffline: Bool {
        crateStatus.state != .enabled
            || fastlaneStatus.state == .needsApproval
            || fastlaneStatus.state == .notResponding
    }

    private func refreshExtensionStatus() {
        crateStatus.refresh()
        fastlaneStatus.refresh()
    }

    var body: some View {
        ZStack {
            // The AppKit split-view host supplies the real behind-window
            // material. Keep this layer clear so SwiftUI does not replace it
            // with a sampled color or a decorative approximation.
            Color.clear

            if let host = model.selectedHost {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        HostHero(
                            host: host,
                            status: model.displayStatus(for: host),
                            wakeState: model.wakeState(for: host),
                            isConnecting: model.activeStream != nil,
                            isEnding: model.endingHostID == host.id,
                            canChooseSymbol: model.hosts.contains { $0.id == host.id },
                            extensionsOffline: extensionsOffline,
                            wake: { Task { await model.wake(host) } },
                            connect: { model.stream(on: host) },
                            chooseSymbol: { symbolName in
                                Task { await model.setIconSymbol(symbolName, for: host) }
                            },
                            openExtensions: {
                                SettingsNavigation.shared.requestedTab = .extensions
                                openSettings()
                            },
                            openLicenses: {
                                SettingsNavigation.shared.requestedTab = .acknowledgements
                                openSettings()
                            })

                        // Stacked, so the card on its way out doesn't push
                        // the new one down the page.
                        ZStack(alignment: .top) {
                            content(for: host)
                                .transition(.opacity)
                        }
                        .fadesHostChanges(model.detail, of: host.id, animation: motion)
                    }
                    .frame(maxWidth: 880, alignment: .leading)
                    .padding(.horizontal, 30)
                    .padding(.top, 30)
                    .padding(.bottom, 36)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            } else if model.hasLoadedHosts {
                EmptyNetworkView(isBlocked: model.isLocalNetworkBlocked,
                                 addHost: { model.addHostPresented = true })
                    .padding(30)
            }
        }
        .frame(minWidth: HostBrowserLayout.minimumDetailWidth,
               minHeight: HostBrowserLayout.minimumDetailHeight)
        .task { refreshExtensionStatus() }
        // Fixing an extension happens in System Settings, so the moment that
        // matters is coming back. Activation is the only signal that covers it.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshExtensionStatus()
        }
    }

    @ViewBuilder
    private func content(for host: HostRecord) -> some View {
        switch model.detail {
        case .noSelection:
            EmptyNetworkView(isBlocked: model.isLocalNetworkBlocked,
                             addHost: { model.addHostPresented = true })

        case .checking:
            CheckingCard(hostName: host.name)
                .id(host.id)

        case .unpaired:
            StatusCard(symbol: "lock.open.display",
                       title: "Pair this PC",
                       message: "Pairing shows a PIN here that you type into the host. Jumpstart uses a USB drive instead, with nothing typed on the PC.") {
                WrappingHStack(spacing: 10, lineSpacing: 8, alignment: .center) {
                    Button("Pair") {
                        model.startPairing(with: host)
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Jumpstart Host") {
                        jumpstartBusy = true
                        Task {
                            await model.beginJumpstart(for: host)
                            jumpstartBusy = false
                        }
                    }
                    .disabled(jumpstartBusy)

                    if jumpstartBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }

        case .networkBlocked:
            StatusCard(symbol: "network.slash",
                       title: "macOS is blocking Serval's network access",
                       message: "Your PC is probably fine. macOS keeps a Local Network switch for each app. When Serval's is off, every host on the network disappears. If it already shows on, turn it off and on, then relaunch Serval.") {
                if let url = LocalNetworkAccess.settingsURL {
                    Button("Open Privacy Settings") {
                        NSWorkspace.shared.open(url)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

        case .unreachable(let reason):
            let missingMAC = host.pairState == .paired && (host.mac == nil || host.mac?.isEmpty == true)
            let suffix = missingMAC
                ? "Wake-on-LAN isn't available because \(host.name) hasn't reported a MAC address yet. Serval will keep checking automatically."
                : "Serval will keep checking automatically."
            StatusCard(symbol: "wifi.exclamationmark",
                       title: "This PC is not answering",
                       message: "\(reason) \(suffix)")

        case .failed(let message):
            StatusCard(symbol: "exclamationmark.triangle",
                       isFailure: true,
                       title: "Could not load this PC",
                       message: message)

        case .ready:
            HostDetailsCard(
                addresses: host.addresses,
                caracalCursor: $inputPreferences.caracalCursor,
                caracalClipboard: $inputPreferences.caracalClipboard,
                caracalColor: $streamPreferences.caracalColor,
                caracalMic: $streamPreferences.caracalMic,
                cursorChanged: { enabled in
                    model.activeStream?.setCaracalCursorEnabled(enabled)
                },
                micChanged: { enabled in
                    model.activeStream?.setMicrophoneEnabled(enabled)
                })
        }
    }
}

/// Shown once a first answer is taking a while. A PC on the same network has
/// answered in under 0.1 seconds, & a spinner that short is only a flash.
private struct CheckingCard: View {
    let hostName: String
    @State private var isLate = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        StatusCard(symbol: "arrow.triangle.2.circlepath",
                   showsProgress: true,
                   title: "Checking \(hostName)",
                   message: "Waiting for the first response. Serval will keep checking in the background.")
            .opacity(isLate ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                withAnimation(HostListMotion.animation(reduceMotion: reduceMotion)) {
                    isLate = true
                }
            }
    }
}

private struct HostHero: View {
    let host: HostRecord
    let status: ConnectionStatus
    let wakeState: AppModel.WakeState
    let isConnecting: Bool
    let isEnding: Bool
    let canChooseSymbol: Bool
    let extensionsOffline: Bool
    let wake: () -> Void
    let connect: () -> Void
    let chooseSymbol: (String?) -> Void
    let openExtensions: () -> Void
    let openLicenses: () -> Void

    @State private var symbolPickerPresented = false
    @State private var pendingSymbol: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var endpoint: String {
        let address = host.preferredAddress ?? "No address"
        guard host.port != CaracalProtocol.apiPort else { return address }
        return "\(address):\(host.port)"
    }

    /// A host with an existing session is connectable too: the launch path
    /// resumes that session instead of starting another one.
    private var canConnect: Bool {
        status == .ready || status == .busy
    }

    private var displayedSymbol: String {
        let requested = symbolPickerPresented ? pendingSymbol : host.iconSymbolName
        return HostSymbolCatalog.resolved(requested, pairState: host.pairState)
    }

    var body: some View {
        HStack(spacing: 20) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(.thinMaterial)
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(.white.opacity(0.09))
                    Image(systemName: displayedSymbol)
                        .font(.system(size: 52, weight: .thin))
                        .foregroundStyle(.primary)
                        .symbolRenderingMode(.hierarchical)
                }
                .frame(width: 92, height: 92)
                .shadow(color: .black.opacity(0.16), radius: 18, y: 9)
                .accessibilityHidden(true)

                if canChooseSymbol {
                    Button {
                        pendingSymbol = HostSymbolCatalog.choice(host.iconSymbolName)
                        symbolPickerPresented = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 24, height: 24)
                            .background(.regularMaterial, in: Circle())
                            .overlay {
                                Circle().strokeBorder(.white.opacity(0.15))
                            }
                            .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
                    }
                    .buttonStyle(.plain)
                    .contentShape(Circle())
                    .offset(x: 8, y: -8)
                    .help("Choose an icon for \(host.name)")
                    .accessibilityLabel("Choose host icon")
                    .popover(isPresented: $symbolPickerPresented, arrowEdge: .top) {
                        HostSymbolPicker(
                            hostName: host.name,
                            pairState: host.pairState,
                            selection: $pendingSymbol,
                            choose: chooseSymbol,
                            done: { symbolPickerPresented = false })
                    }
                }
            }
            .frame(width: 92, height: 92)

            VStack(alignment: .leading, spacing: 7) {
                Text(host.name)
                    .font(.system(size: 28, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 8) {
                    StatusBadge(status: status)
                        .fadesHostChanges(status, of: host.id,
                                          animation: HostListMotion.animation(reduceMotion: reduceMotion))

                    if extensionsOffline {
                        ExtensionsOfflineBadge(open: openExtensions)
                    }
                }

                HStack(spacing: 10) {
                    Label(endpoint, systemImage: "network")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(endpoint)
                    Button("Code", systemImage: "chevron.left.forwardslash.chevron.right", action: openLicenses)
                        .buttonStyle(.link)
                        .fixedSize()
                        .help("Open source code and licenses in Settings")
                        .accessibilityLabel("Caracal source code and licenses")
                }
                .font(.system(size: 12))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            VStack(spacing: 8) {
                Button(action: connect) {
                    HStack(spacing: 8) {
                        if isEnding {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text("Connect")
                    }
                    .frame(width: 112)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canConnect || isConnecting || isEnding)

                WakeButton(hostID: host.id, state: wakeState, hostName: host.name, wake: wake)
            }
            .fixedSize()
        }
    }
}

/// The fixed set keeps the picker useful and prevents a stored name from
/// becoming an empty image if it is misspelled or unavailable on this macOS.
@MainActor private enum HostSymbolCatalog {
    /// No "pc": it is what Default already shows for a paired host, and as its
    /// own tile it was a second copy of the first one.
    static let names = [
        "desktopcomputer",
        "play.desktopcomputer",
        "desktopcomputer.and.arrow.down",
        "desktopcomputer.trianglebadge.exclamationmark",
        "desktopcomputer.and.macbook",
        "lock.display",
        "lock.open.display",
        "display.trianglebadge.exclamationmark",
        "tv",
        "sparkles.tv",
        "4k.tv",
        "play.tv",
        "tv.and.mediabox",
        "inset.filled.rectangle.and.person",
        "inset.filled.rectangle.and.person.slash",
        "inset.filled.rectangle.and.person.filled.circle.fill",
        "plus.rectangle.on.rectangle"
    ]

    static let availableNames = names.filter {
        NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil
    }

    static func pairStateSymbol(for pairState: PairState) -> String {
        pairState == .paired ? "pc" : "lock.display"
    }

    static func resolved(_ requested: String?, pairState: PairState) -> String {
        guard let requested = choice(requested) else {
            return pairStateSymbol(for: pairState)
        }
        return requested
    }

    /// A stored icon as the picker should treat it: nil for Default, which
    /// includes "pc" saved before it stopped being a separate tile and any
    /// name this macOS does not have.
    static func choice(_ stored: String?) -> String? {
        guard let stored, availableNames.contains(stored) else { return nil }
        return stored
    }
}

/// A roomy native popover with the selected symbol held above a scrollable
/// adaptive grid, close to the way macOS keeps an emoji preview over its grid.
private struct HostSymbolPicker: View {
    let hostName: String
    let pairState: PairState
    @Binding var selection: String?
    let choose: (String?) -> Void
    let done: () -> Void

    private let columns = [
        GridItem(.adaptive(minimum: 84, maximum: 94), spacing: 14)
    ]

    private var previewSymbol: String {
        HostSymbolCatalog.resolved(selection, pairState: pairState)
    }

    private var selectionName: String {
        selection ?? "Default"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Host icon")
                        .font(.headline)
                    Text(hostName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            VStack(spacing: 9) {
                Image(systemName: previewSymbol)
                    .font(.system(size: 72, weight: .thin))
                    .symbolRenderingMode(.hierarchical)
                    .frame(height: 80)
                    .contentTransition(.symbolEffect(.replace))

                Text(selectionName)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(selectionName)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 16)

            Divider()

            ScrollView(.vertical) {
                LazyVGrid(columns: columns, spacing: 14) {
                    SymbolChoice(
                        symbol: HostSymbolCatalog.pairStateSymbol(for: pairState),
                        accessibilityName: "Default",
                        selected: selection == nil,
                        label: "Default") {
                            select(nil)
                        }

                    ForEach(HostSymbolCatalog.availableNames, id: \.self) { symbolName in
                        SymbolChoice(
                            symbol: symbolName,
                            accessibilityName: symbolName,
                            selected: selection == symbolName) {
                                select(symbolName)
                            }
                    }
                }
                .padding(20)
            }
            .scrollIndicators(.visible)
        }
        .frame(width: 460, height: 450)
    }

    private func select(_ symbolName: String?) {
        selection = symbolName
        choose(symbolName)
    }
}

private struct SymbolChoice: View {
    let symbol: String
    let accessibilityName: String
    let selected: Bool
    var label: String?
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 7) {
                    Image(systemName: symbol)
                        .font(.system(size: label == nil ? 32 : 27, weight: .light))
                        .symbolRenderingMode(.hierarchical)
                        .frame(height: 38)

                    if let label {
                        Text(label)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(7)
                }
            }
            .frame(height: 76)
            .background(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.045),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.55)
                                           : Color.primary.opacity(0.08))
            }
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(accessibilityName)
        .accessibilityLabel(accessibilityName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Wake-on-LAN as one control that reports what it did.
///
/// A magic packet is unacknowledged by design: nothing comes back from a
/// sleeping network card, and the machine answering later is the only evidence
/// the packet landed. So the button holds the question open rather than
/// pretending it was answered on click. It spins while the host is silent, and
/// after ``AppModel/wakeReplyDeadline`` it says the wake did not take, in red,
/// still pressable so a second one is a click away. A host that turns up later
/// than that still clears it: the state is derived from the host answering, not
/// from a timer alone.
///
/// The grey unpressable button is the resting state for a machine that is
/// already up, which is most of the time somebody is looking at this pane.
private struct WakeButton: View {
    let hostID: HostRecord.ID
    let state: AppModel.WakeState
    let hostName: String
    let wake: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var checkingSettled = false

    private static let checkingWakeDelay = Duration.seconds(3)

    private struct CheckingKey: Equatable {
        let hostID: HostRecord.ID
        let isChecking: Bool
    }

    private enum VisualAppearance: Hashable {
        case disabledWake
        case missingMAC
        case ready
        case waiting
        case failed
    }

    private var effectiveState: AppModel.WakeState {
        state == .checking && checkingSettled ? .ready : state
    }

    private var visualAppearance: VisualAppearance {
        switch effectiveState {
        case .unpaired, .noAddress, .notNeeded, .checking: .disabledWake
        case .missingMAC: .missingMAC
        case .ready: .ready
        case .waiting: .waiting
        case .failed: .failed
        }
    }

    var body: some View {
        ZStack {
            Button(action: wake) {
                content
                    // One width across every state, so the button does not resize
                    // under the pointer as a wake is sent and answered.
                    .frame(width: 112)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .tint(tint)
            .disabled(!effectiveState.isPressable)
            .help(help)
            // Never animate the native bezel in place: interpolating tint and
            // enabled state on one NSButton passes through a bright untinted frame
            // on macOS. Instead, crossfade between distinct appearances below.
            .animation(nil, value: effectiveState)
            .id(visualAppearance)
            .transition(.opacity)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: visualAppearance)
        // Keep Wake disabled briefly while a probe begins so awake LAN hosts
        // settle straight to online without flashing an enabled Wake button.
        .task(id: CheckingKey(hostID: hostID, isChecking: state == .checking)) {
            checkingSettled = false
            guard state == .checking else { return }
            try? await Task.sleep(for: Self.checkingWakeDelay)
            guard !Task.isCancelled else { return }
            checkingSettled = true
        }
    }

    @ViewBuilder
    private var content: some View {
        switch effectiveState {
        case .waiting:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Waking")
            }
        case .failed:
            Label("Failed", systemImage: "exclamationmark.triangle.fill")
        case .missingMAC:
            Label("No MAC", systemImage: "power")
        case .unpaired, .noAddress, .notNeeded, .checking, .ready:
            Label("Wake", systemImage: "power")
        }
    }

    private var tint: Color? {
        switch effectiveState {
        case .failed: .servalError
        case .ready, .waiting: nil
        case .unpaired, .missingMAC, .noAddress, .notNeeded, .checking: .gray
        }
    }

    private var help: String {
        switch effectiveState {
        case .unpaired:
            "Pair with this host to enable Wake-on-LAN"
        case .missingMAC:
            "\(hostName) hasn't reported a MAC address yet. Wake-on-LAN requires the host's MAC address."
        case .noAddress:
            "\(hostName) has no address on record"
        case .notNeeded:
            "\(hostName) is already answering"
        case .checking:
            "Checking whether \(hostName) is answering"
        case .ready:
            "Send a Wake-on-LAN packet to \(hostName)"
        case .waiting:
            "Waiting for \(hostName) to answer"
        case .failed:
            "\(hostName) did not answer within two minutes. Press to send another packet."
        }
    }
}

private struct StatusBadge: View {
    let status: ConnectionStatus

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(status.indicator.dotColor)
                .frame(width: 7, height: 7)
            Text(status.shortLabel)
                .font(.system(size: 11, weight: .semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(status.indicator.dotColor.opacity(0.12), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(status.indicator.dotColor.opacity(0.20))
        }
        .fixedSize()
    }
}

/// The host status pill's red sibling, shown only while an extension that
/// should be answering is not: the Crate drive switched off or not
/// installed, or WiFi Fastlane installed but still waiting for approval.
/// Both fixes live in Settings, Extensions, so the badge is a button there;
/// that pane names the culprit and holds the switch.
private struct ExtensionsOfflineBadge: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 7) {
                Circle()
                    .fill(.servalError)
                    .frame(width: 7, height: 7)
                Text("Extension(s) offline")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.servalError)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.servalError.opacity(0.12), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.servalError.opacity(0.20))
            }
            .fixedSize()
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
        .help("An extension is off or waiting for approval. Opens Extensions in Settings.")
        .accessibilityLabel("Extensions offline")
        .accessibilityHint("Opens Extensions in Settings")
    }
}

private struct HostDetailsCard: View {
    let addresses: HostAddresses
    @Binding var caracalCursor: Bool
    @Binding var caracalClipboard: Bool
    @Binding var caracalColor: Bool
    @Binding var caracalMic: Bool
    let cursorChanged: (Bool) -> Void
    let micChanged: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pathsExpanded = false

    var body: some View {
        DetailCard(title: "Quick settings", symbol: "slider.horizontal.3") {
            QuickToggle(symbol: "interface.window.and.pointer.arrow",
                        title: "Caracal Cursor",
                        isOn: $caracalCursor)
                .onChange(of: caracalCursor) { _, enabled in
                    cursorChanged(enabled)
                }

            // No live handler. Turning sharing on or off takes effect on the
            // next stream, the same as the host's own `clipboard_sync` key:
            // starting a clipboard session mid-stream would have to invent a
            // baseline for two clipboards that have already diverged.
            QuickToggle(symbol: "doc.on.clipboard",
                        title: "Caracal Clipboard",
                        isOn: $caracalClipboard)

            // No live handler either. The white level is named to the host in
            // the launch query, so a change here applies to the next stream.
            QuickToggle(symbol: "sun.max",
                        title: "Caracal Color",
                        isOn: $caracalColor)

            // The microphone toggle takes effect during the current stream.
            QuickToggle(symbol: "mic",
                        title: "Caracal Chat",
                        isOn: $caracalMic)
                .onChange(of: caracalMic) { _, enabled in
                    micChanged(enabled)
                }

            // Collapsed by default. The addresses are diagnostic — which paths
            // this PC answers on — and the switches above them are what anyone
            // opens this card for.
            SectionDivider(title: "Connection paths",
                           symbol: "point.3.connected.trianglepath.dotted",
                           isExpanded: $pathsExpanded)

            if pathsExpanded {
                ConnectionPaths(addresses: addresses)
                    // Under Reduce Motion the rows fade rather than slide, the
                    // same trade the stream's status card makes: the card still
                    // resizes, but nothing travels.
                    .transition(reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.12)
                                : .snappy(duration: 0.22),
                   value: pathsExpanded)
    }
}

/// One switch in the Quick settings card: symbol, name, and the toggle.
private struct QuickToggle: View {
    let symbol: String
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 19))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
                .accessibilityHidden(true)

            Text(title)
                .font(.system(size: 13, weight: .medium))

            Spacer(minLength: 8)

            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }
}

private struct SectionDivider: View {
    let title: String
    let symbol: String
    /// When present the divider is also the control that opens its section, and
    /// its symbol becomes the chevron rather than sitting beside one: the row is
    /// eleven-point text between two hairlines, and a second glyph on it reads
    /// as clutter where a changing one reads as state.
    var isExpanded: Binding<Bool>?

    private var effectiveSymbol: String {
        guard let isExpanded else { return symbol }
        return isExpanded.wrappedValue ? "chevron.up" : "chevron.down"
    }

    private var label: some View {
        HStack(spacing: 12) {
            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(height: 1)

            Label(title, systemImage: effectiveSymbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .fixedSize()

            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(height: 1)
        }
        .padding(.vertical, 3)
    }

    var body: some View {
        if let isExpanded {
            Button {
                isExpanded.wrappedValue.toggle()
            } label: {
                label
                    // The hairlines are most of the row's width, so the whole
                    // strip has to be the target rather than just the text.
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded.wrappedValue ? "Hides this section" : "Shows this section")
        } else {
            label.accessibilityAddTraits(.isHeader)
        }
    }
}

/// Every address this one machine is known by. A host can answer on several
/// paths at once, so none is marked active; the connection race chooses the LAN
/// path whenever it answers.
private struct ConnectionPaths: View {
    let addresses: HostAddresses

    private var paths: [(label: String, symbol: String, address: String)] {
        var seen = Set<String>()
        return [("Local", "house", addresses.local),
                ("IPv6", "network", addresses.ipv6),
                ("Remote", "antenna.radiowaves.left.and.right", addresses.remote),
                ("Manual", "keyboard", addresses.manual)]
            .compactMap { label, symbol, address in
                guard let address, !address.isEmpty,
                      seen.insert(address).inserted else { return nil }
                return (label, symbol, address)
            }
    }

    var body: some View {
        if paths.isEmpty {
            Text("No known addresses")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(paths.enumerated()), id: \.element.address) { index, path in
                    if index > 0 {
                        Divider()
                            .padding(.leading, 32)
                    }

                    HStack(spacing: 10) {
                        Image(systemName: path.symbol)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                            .accessibilityHidden(true)
                        Text(path.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .leading)
                        Text(path.address)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(path.address)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }
}

private struct DetailCard<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder var content: Content

    init(title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)

            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.08))
        }
    }
}

private struct StatusCard<Actions: View>: View {
    let symbol: String
    /// Draws the symbol in the error color. A PC that is off or asleep hasn't
    /// failed, so its card stays gray.
    var isFailure = false
    var showsProgress = false
    let title: String
    let message: String?
    @ViewBuilder var actions: Actions

    init(symbol: String, isFailure: Bool = false, showsProgress: Bool = false,
         title: String, message: String?,
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.symbol = symbol
        self.isFailure = isFailure
        self.showsProgress = showsProgress
        self.title = title
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(.white.opacity(0.06))
                if showsProgress {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(isFailure ? AnyShapeStyle(.servalError)
                                                   : AnyShapeStyle(.secondary))
                }
            }
            .frame(width: 48, height: 48)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 7) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                if let message {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
                    .padding(.top, 5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .frame(maxWidth: 680, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.08))
        }
    }
}

/// Shown when nothing has been discovered and nothing has been added.
struct EmptyNetworkView: View {
    /// macOS is refusing Serval the local network, so the list being empty
    /// says nothing about which hosts are out there.
    let isBlocked: Bool
    let addHost: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.thinMaterial)
                Image(systemName: isBlocked ? "network.slash" : "display")
                    .font(.system(size: 38, weight: .thin))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 82, height: 82)
            .accessibilityHidden(true)

            Text(isBlocked ? "macOS is blocking Serval's network access" : "No hosts on this network")
                .font(.system(size: 18, weight: .semibold))
            Text(isBlocked
                ? "macOS keeps a Local Network switch for each app, & Serval's is off. Turn it on & hosts show up here within 10 seconds. If it already shows on, turn it off & on, then relaunch Serval."
                : "Serval looks for Caracal over Bonjour while this window is open. A host on another subnet, or behind a router that drops mDNS, will not show up here. Add it by address instead.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if isBlocked, let url = LocalNetworkAccess.settingsURL {
                Button("Open Privacy Settings") {
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 3)
            } else {
                Button("Add host by address", action: addHost)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 3)
            }
        }
        .padding(34)
        .frame(maxWidth: 540)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.08))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

import AppKit
import Foundation
import MoonlightCore
import Network
import Observation
import os

/// What the detail pane is showing. Every one of these has a view; there is no
/// state that renders as a blank pane.
enum DetailState: Equatable {
    case noSelection
    case unpaired
    case checking
    case unreachable(String)
    /// The verified Local Network denial: the problem is this Mac's
    /// Settings, not any host, and the pane offers the switch itself.
    case networkBlocked
    case ready
    case failed(String)
}

/// A pairing attempt in flight, or the result of one.
struct PairingAttempt: Equatable, Identifiable {
    enum Phase: Equatable {
        case waiting
        case failed(String)
    }

    let id = UUID()
    var hostID: HostRecord.ID
    var hostName: String
    var pin: String
    var phase: Phase = .waiting
}

/// A jumpstart pairing in flight: the signed file is written, and the drive
/// is somewhere between this Mac and the host.
struct JumpstartAttempt: Equatable {
    enum Phase: Equatable {
        case waiting
        case paired
        /// The host read the file and refused it. The string says what it did
        /// and what to do next, because the drive is in another room and there
        /// is nothing else here to look at.
        case refused(String)
    }

    var hostID: HostRecord.ID
    var hostName: String
    /// The drive jumpstart.txt was written to, so the sheet can offer to eject
    /// it before the walk to the host. Nil only if the mount could not be
    /// named, which the write above would already have refused.
    var driveURL: URL?
    var driveEjected = false
    /// Why an eject was refused, shown beside the button. A drive still busy
    /// is the ordinary case and the user can just press it again.
    var ejectFailure: String?
    var phase: Phase = .waiting

    /// The volume name as the Finder shows it, e.g. "STICK".
    var driveName: String? { driveURL?.lastPathComponent }
}

/// The result of a manual add-by-address. Either the address answered and the
/// host is ready for the PIN dialog, or nothing was stored and the sentence
/// says why.
enum AddHostOutcome {
    case readyToPair(HostRecord)
    case rejected(String)
}

/// Everything the window shows, and the only place that talks to the package.
///
/// The model is MainActor-isolated because it is view state. It stays off the
/// main thread for work: every `MoonlightCore` call it makes is either a
/// nonisolated async function or an actor method, both of which run on the
/// cooperative pool rather than hopping back here, so only the assignments
/// that follow an `await` land on the main actor.
@MainActor
@Observable
final class AppModel {
    /// A typed address is checked while a sheet is visibly waiting. Host-list
    /// monitoring keeps the ordinary ten-second request ceiling because it can
    /// tolerate a slow VPN or a waking machine; interactive entry cannot.
    private static let enteredAddressTimeout: TimeInterval = 3

    /// The saved hosts: everything in `hosts.json`. A host gets here by being
    /// added by hand or by being paired with, and it stays until it is removed.
    private(set) var hosts: [HostRecord] = []

    /// Hosts on the network that nothing is saved for. In memory only, for as
    /// long as they answer. Pairing with one saves it and moves it into
    /// ``hosts``. ``HostPresence`` holds the rules.
    private(set) var discoverable: [HostRecord] = []

    /// Machines advertising Caracal that have never answered. There is nothing
    /// to stream to or pair with yet, and the fix is usually a router or
    /// firewall setting, which selecting one explains.
    private(set) var unanswered: [HostRecord] = []

    /// Whether macOS is refusing Serval the local network, learned from the
    /// Bonjour browse or from a probe. An empty list means nothing while it is.
    var isLocalNetworkBlocked: Bool {
        isBrowseBlocked || statuses.values.contains(.networkBlocked)
    }
    private(set) var isBrowseBlocked = false

    @ObservationIgnored private var presence = HostPresence()

    private(set) var statuses: [HostRecord.ID: HostStatus] = [:]
    /// Whether the saved list has been read. Until then an empty list is only
    /// one that hasn't loaded.
    private(set) var hasLoadedHosts = false
    private(set) var storeLoadFailure: String?
    private(set) var identityFailure: String?

    /// Derived directly from ``statuses`` and ``selectedHost`` so the sidebar
    /// and detail pane can never fall out of sync.
    var detail: DetailState {
        if let storeLoadFailure {
            return .failed(storeLoadFailure)
        }
        guard let host = selectedHost else {
            return .noSelection
        }
        switch status(for: host) {
        case .unknown, .checking:
            return .checking
        case .unreachable(let reason):
            return .unreachable(reason)
        case .networkBlocked:
            return .networkBlocked
        case .online:
            return host.pairState == .paired && host.pinnedServerCertDER != nil
                ? .ready : .unpaired
        }
    }

    var pairingAttempt: PairingAttempt?
    var jumpstartAttempt: JumpstartAttempt?
    /// Why a jumpstart started from a host already on screen never got as far
    /// as writing a file. The typed-in flow shows this inside the add sheet;
    /// started from the detail pane there is no sheet yet to put it in.
    private(set) var jumpstartFailure: String?
    var addHostPresented = false

    /// A host the add sheet verified and queued for PIN pairing. The sheet
    /// sets it, then dismisses; the add sheet's `onDismiss` opens the PIN
    /// dialog, so the two sheets never try to present in the same instant.
    var pendingPairHostID: HostRecord.ID?

    /// The session on screen, if any. One at a time: the C core supports one
    /// connection per process, so a second would fail anyway.
    private(set) var activeStream: StreamController?

    /// The host whose session is still shutting down after its window has gone.
    /// Its Connect button stays disabled until the old core connection releases
    /// the one slot the next connection needs.
    private(set) var endingHostID: HostRecord.ID?

    /// The one scene window while it is showing the host browser, and whether a
    /// stream has been presented over it since the browser last had its frame.
    ///
    /// A stream applies its own aspect ratio before entering custom fullscreen.
    /// That shape belongs to the disposable stream window, so the browser gets
    /// the launch frame back only after the stream has restored its chrome and
    /// left fullscreen.
    @ObservationIgnored private weak var browserWindow: NSWindow?
    @ObservationIgnored private var browserFrameNeedsReset = false

    /// The content width the window is animating to on its way back to the
    /// browser, nil once it has stopped. The host page takes its final width
    /// on the first step instead of being laid out again on every one.
    @ObservationIgnored private(set) var browserResizeTargetWidth: CGFloat?
    /// Tells the browser's split view that the window has stopped.
    @ObservationIgnored var onBrowserResizeEnded: (() -> Void)?
    @ObservationIgnored private var browserResizeGeneration = 0

    /// The last session's teardown, while it is still running. The next launch
    /// waits on this, and it is the only thing that does.
    ///
    /// The core publishes one connection slot and does not release it until the
    /// previous session's `LiStopConnection` returns, so a launch that overtook
    /// a teardown would be refused with `alreadyRunning`. Holding the start
    /// here rather than the stop puts that wait where nobody feels it: a
    /// connect already shows a progress card, and the host takes seconds to
    /// start a desktop session regardless.
    private var streamTeardown: Task<Void, Never>?
    /// Which `endStream` owns ``streamTeardown``. Each call takes the next
    /// number, and a teardown body that finds a higher one has been replaced
    /// and leaves the shared state to its successor.
    @ObservationIgnored private var streamTeardownSerial = 0

    var selectedHostID: HostRecord.ID? {
        didSet {
            guard selectedHostID != oldValue else { return }
            if let host = selectedHost, activeStream == nil {
                Task { await refresh(host) }
            }
        }
    }

    // `nonisolated` so the probe closures, which run off the main actor, can
    // say why an address failed. A `Logger` is thread-safe by contract.

    private let store = HostStore()
    private let discovery = HostDiscovery()
    private let identityStore = KeychainIdentityStore()
    private var identity: ClientIdentity?
    private var jumpstartPollTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var inFlightProbes: [HostRecord.ID: Task<Void, Never>] = [:]
    private var probeGenerations: [HostRecord.ID: UInt64] = [:]
    private let refreshClock = ContinuousClock()
    private var lastProbeAt: [HostRecord.ID: ContinuousClock.Instant] = [:]
    private var lastAnswerAt: [HostRecord.ID: ContinuousClock.Instant] = [:]
    /// Misses in a row, for ``HostPollPolicy/forgives(misses:sinceAnswer:)``.
    private var missCounts: [HostRecord.ID: Int] = [:]
    /// Hosts Bonjour had news of, and when to stop asking them more often.
    private var watchedUntil: [HostRecord.ID: ContinuousClock.Instant] = [:]
    /// When every address of a host was last asked, not only the known one.
    private var lastFullRaceAt: [HostRecord.ID: ContinuousClock.Instant] = [:]
    /// Watches this Mac's own default path while the refresh loop runs. A probe
    /// miss reads as evidence about the host, and it looks the same when this
    /// Mac is the one with no network.
    /// See ``noteClientPath(isUsable:interfaces:)``.
    private var pathWatch: NWPathMonitor?
    /// What ``pathWatch`` has said, and whether a miss counts yet.
    private var clientPath: ClientPath?
    private var lastWokeAt: ContinuousClock.Instant?
    /// Hosts currently answering only through the unpinned TLS fallback. The
    /// transport problem is logged when a host enters this set, not on every
    /// otherwise-successful serverinfo poll.
    private var unpinnedFallbackHosts: Set<HostRecord.ID> = []
    /// Paired hosts that answered online without reporting a usable MAC
    /// address, logged once per run instead of on every poll.
    private var missingMACLogged: Set<HostRecord.ID> = []
    /// Streaming/control clients, kept separate from background status polling
    /// so long-lived stream HTTP calls never share a session with probes.
    private var clients: [ClientKey: CachedClient] = [:]
    /// Dedicated polling clients for `/serverinfo` checks.
    private var pollClients: [ClientKey: CachedClient] = [:]
    /// The one startup pass. The first caller creates it; everyone after
    /// awaits the same task. Replaces a `hasStarted` flag that flipped before
    /// the loads finished, so it could only say "entered", never "done" — and
    /// an intent that trusted it still read an empty host list.
    private var startup: Task<Void, Never>?

    /// Hosts with a probe currently in flight.
    var probing: Set<HostRecord.ID> { Set(inFlightProbes.keys) }

    /// Every row the sidebar shows, saved and merely visible alike.
    var allHosts: [HostRecord] { hosts + discoverable + unanswered }

    /// Everything being polled: the rows, and the machines Bonjour can see that
    /// have not earned one.
    private var tracked: [HostRecord] { hosts + presence.pollable }

    var selectedHost: HostRecord? {
        allHosts.first { $0.id == selectedHostID }
    }

    /// Receives the shared scene window from the browser view.
    /// Keeping the reference is not observable state; it exists only so stream
    /// startup can capture the frame before presenting the stream.
    func rememberBrowserWindow(_ window: NSWindow) {
        browserWindow = window
    }

    /// Puts the browser back at the size and place a fresh launch gives it,
    /// centered on the display the stream ended on, after the stream has
    /// finished putting the ordinary title bar back. This used to restore the
    /// frame from before the stream, so a browser dragged larger came back
    /// larger while a relaunch opened it at the default. The stream grows into
    /// its aspect-fit two-thirds frame with AppKit's frame animator, so use
    /// that same motion on the way back instead of snapping the browser into
    /// place after the crossfade.
    func resetBrowserWindowFrame(on window: NSWindow, animated: Bool) {
        guard browserFrameNeedsReset else { return }
        browserFrameNeedsReset = false
        browserWindow = window
        guard let screen = window.screen ?? NSScreen.main else { return }
        let restored = HostBrowserLayout.launchFrame(for: window, on: screen)
        if window.frame != restored {
            if animated && window.isVisible {
                let startContent = window.contentRect(forFrameRect: window.frame).size
                let targetContent = window.contentRect(forFrameRect: restored).size
                let animationFloor = NSSize(
                    width: min(startContent.width, targetContent.width),
                    height: min(startContent.height, targetContent.height))
                (window as? StreamPresentationWindow)?.enforcesLiveResizeMinimum = false
                window.contentMinSize = animationFloor
                window.minSize = window.frameRect(
                    forContentRect: NSRect(origin: .zero, size: animationFloor)).size
                browserResizeTargetWidth = targetContent.width
                browserResizeGeneration += 1
                let generation = browserResizeGeneration
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.36
                    context.allowsImplicitAnimation = true
                    window.animator().setFrame(restored, display: true)
                } completionHandler: { [weak self, weak window] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        // Runs on every way out, so a stream started or a
                        // window closed mid-animation can't leave the page held.
                        defer {
                            if generation == self.browserResizeGeneration {
                                self.browserResizeTargetWidth = nil
                                self.onBrowserResizeEnded?()
                            }
                        }
                        guard let window, self.activeStream == nil else { return }
                        if window.frame != restored {
                            window.setFrame(restored, display: true)
                        }
                        HostBrowserLayout.enforceMinimumContentSize(on: window)
                    }
                }
            } else {
                window.setFrame(restored, display: true)
                HostBrowserLayout.enforceMinimumContentSize(on: window)
            }
        } else {
            HostBrowserLayout.enforceMinimumContentSize(on: window)
        }
    }

    func status(for host: HostRecord) -> HostStatus {
        statuses[host.id] ?? .unknown
    }

    /// The unified status for a host, the same vocabulary the stream toast
    /// speaks. Feeds the sidebar row and the detail pane so both name a host's
    /// state the same way.
    func connectionStatus(for host: HostRecord) -> ConnectionStatus {
        .host(status(for: host), isPaired: host.pairState == .paired)
    }

    /// The status for the window, where a host that hasn't been asked yet is
    /// about to be. Two labels in the first moments of a launch say no more
    /// than one.
    func displayStatus(for host: HostRecord) -> ConnectionStatus {
        let status = connectionStatus(for: host)
        return status == .unknown ? .checking : status
    }

    // MARK: - Lifecycle

    /// Begins startup without waiting on it, creating the shared task on the
    /// first call. `applicationDidFinishLaunching` kicks this so a launch that
    /// never mounts the browser view — an intent run, a background
    /// `open -g serval://` — still loads the host list.
    @discardableResult
    func ensureStarted() -> Task<Void, Never> {
        if let startup { return startup }
        let task = Task { await performStart() }
        startup = task
        return task
    }

    /// Reads the stored hosts and mints the client identity if this is the
    /// first launch. Both run off the main actor.
    ///
    /// The work runs once per launch, and this returns only when it has
    /// finished, so an intent that resolves a host after awaiting it sees the
    /// real list rather than the empty array the store had yet to fill. The
    /// browser view is torn down and rebuilt around every stream, so its
    /// `.task` calls this again on the way back; rereading the store and
    /// re-minting the identity to answer that is work nobody asked for. Later
    /// calls only await the first.
    ///
    /// It asks no host anything. ``startAutoRefresh`` runs the first pass, and
    /// the same `.task` starts it a line later, so refreshing here would only
    /// mean probing every host twice at launch.
    func start() async {
        await ensureStarted().value
    }

    private func performStart() async {
        do {
            try await store.load()
            hosts = await store.all()
            storeLoadFailure = nil
        } catch {
            storeLoadFailure = "Could not read the host list at ~/Library/Application Support/Serval. \(error.localizedDescription)"
        }
        hasLoadedHosts = true
        watchForWake()

        do {
            identity = try await ClientIdentity.loadOrCreate(store: identityStore)
            ServalLog.event(.identityReady, "client identity ready")
        } catch {
            // Without an identity nothing can pair, so this is worth saying
            // plainly rather than failing later at the first handshake. The
            // alert tells the user; the log carries the OSStatus that says
            // which Keychain call refused and why.
            ServalLog.failure(.identityUnavailable, "client identity unavailable: \(String(describing: error))")
            identityFailure = "Serval could not create its client certificate in the Keychain, so it cannot pair with a host. \(error.localizedDescription)"
        }

        // The pairing transcript used to be copied into the unified log here, so
        // tooling could read it past the container boundary. It now goes
        // straight into the app log as `PAIR-010` lines while the pairing runs,
        // and the Stream tab opens that folder, so there is nothing left to hand
        // anywhere.

        adopt(hosts)
    }

    /// Bonjour browsing, which runs while the host list is on screen.
    func startDiscovery() {
        guard discoveryTask == nil else { return }
        let stream = discovery.start()
        discoveryTask = Task { [weak self] in
            for await snapshot in stream {
                await self?.absorb(snapshot)
            }
        }
    }

    func stopDiscovery() {
        discovery.stop()
        discoveryTask?.cancel()
        discoveryTask = nil
    }

    /// Takes in what Bonjour can see now. Asks new machines who they are
    /// without waiting on the answers: a PC that is asleep must not hold back
    /// news about the others.
    private func absorb(_ snapshot: DiscoverySnapshot) async {
        let blocked = snapshot.state == .blocked
        if isBrowseBlocked != blocked {
            isBrowseBlocked = blocked
        }
        // The browse is being reopened, and what it last said still stands.
        guard snapshot.state != .interrupted else { return }
        let ask = presence.ingest(snapshot.hosts, at: refreshClock.now)
        for id in ask {
            watchedUntil[id] = refreshClock.now.advanced(by: HostPollPolicy.watchWindow)
        }
        publishPresence()
        await mergeIdentified()
        guard activeStream == nil else { return }
        for host in tracked where ask.contains(host.id) {
            Task { await refresh(host, force: true) }
        }
    }

    /// Files the live addresses of every identified machine under the host it
    /// is, and asks a host again when that changes how it can be reached.
    ///
    /// Only when there is something new to file. A host reached over a VPN
    /// reports that address as its LAN one, and filing the same advertisement
    /// over it again on every poll would rewrite `hosts.json` each time.
    private func mergeIdentified() async {
        let identified = presence.identified
        let state = MergeState(identified: identified, storedUUIDs: hosts.map(\.hostUUID))
        guard !identified.isEmpty, state != lastMerge else { return }
        lastMerge = state
        let before = Dictionary(hosts.map { ($0.id, $0.addresses) }, uniquingKeysWith: { first, _ in first })
        do {
            adopt(try await store.merge(discovered: identified))
        } catch {
            identityFailure = "Could not save the host list. \(error.localizedDescription)"
            return
        }
        for host in hosts {
            guard let old = before[host.id], old != host.addresses else { continue }
            lastFullRaceAt[host.id] = nil
            if activeStream == nil, status(for: host).serverInfo == nil {
                Task { await refresh(host, force: true) }
            }
        }
    }

    /// What ``mergeIdentified()`` last worked from.
    private struct MergeState: Equatable {
        var identified: [DiscoveredHost]
        var storedUUIDs: [String?]
    }
    @ObservationIgnored private var lastMerge: MergeState?

    /// Takes a new stored list, and brings along everything derived from it.
    private func adopt(_ records: [HostRecord]) {
        // `@Observable` invalidates on the write, not on the value, so writing
        // an identical list on every poll would rebuild the sidebar for a host
        // that had said the same thing as last time.
        if hosts != records {
            hosts = records
        }
        settleOwnership()
        publishPresence()
    }

    private func settleOwnership() {
        let answering = statuses.compactMap { $0.value.serverInfo == nil ? nil : $0.key }
        presence.settleOwnership(among: hosts, answering: Set(answering))
    }

    /// Brings the rows on screen in line with ``presence``, and lets go of
    /// everything held for a machine nothing tracks any more.
    private func publishPresence() {
        let rows = presence.discoverable(holding: pairingAttempt?.hostID)
        let silent = presence.unanswered(at: refreshClock.now, besides: hosts)
        func names(_ hosts: [HostRecord]) -> String {
            hosts.isEmpty ? "none" : hosts.map(\.name).joined(separator: ", ")
        }
        if names(discoverable) != names(rows) || names(unanswered) != names(silent) {
            ServalLog.event(.discoveredHostsChanged,
                            "discoverable: \(names(rows)); advertising without answering: \(names(silent))")
        }
        if discoverable != rows {
            discoverable = rows
        }
        if unanswered != silent {
            unanswered = silent
        }
        forgetUntracked()
        reconcileSelection()
        if selectedHostID == nil {
            selectedHostID = allHosts.first?.id
        }
    }

    /// Takes a machine off the Not answering list until it answers.
    func hideUntilItAnswers(_ host: HostRecord) {
        presence.hide(host.id)
        publishPresence()
    }

    @ObservationIgnored private var lastTracked: Set<HostRecord.ID> = []

    private func forgetUntracked() {
        let live = Set(tracked.map(\.id)).union(discoverable.map(\.id))
        guard live != lastTracked else { return }
        lastTracked = live
        if statuses.keys.contains(where: { !live.contains($0) }) {
            statuses = statuses.filter { live.contains($0.key) }
        }
        for (id, session) in wakeSessions where !live.contains(id) {
            session.deadlineTask?.cancel()
            wakeSessions[id] = nil
        }
        for (id, task) in inFlightProbes where !live.contains(id) {
            task.cancel()
            inFlightProbes[id] = nil
        }
        // `probeGenerations` is kept: a machine that comes back has its old id,
        // and a number used twice would let a cancelled probe speak for it.
        lastProbeAt = lastProbeAt.filter { live.contains($0.key) }
        lastAnswerAt = lastAnswerAt.filter { live.contains($0.key) }
        missCounts = missCounts.filter { live.contains($0.key) }
        lastFullRaceAt = lastFullRaceAt.filter { live.contains($0.key) }
        watchedUntil = watchedUntil.filter { live.contains($0.key) }
        unpinnedFallbackHosts.formIntersection(live)
        missingMACLogged.formIntersection(live)
        clients = clients.filter { live.contains($0.key.hostID) }
        pollClients = pollClients.filter { live.contains($0.key.hostID) }
    }

    // MARK: - Refresh

    private static let schedulerTick = Duration.seconds(1)
    private static let wakePollInterval = Duration.seconds(2)
    /// How long wake polling stays at the fast 2s cadence: the whole reply
    /// deadline plus one minute past it.
    private static let wakeWatchDuration = wakeReplyDeadline + .seconds(60)

    /// Whether the host browser window is currently visible on screen.
    private(set) var isBrowserVisible = true
    @ObservationIgnored private var lastAppliedBrowserVisible: Bool?

    /// Starts or stops Bonjour discovery and periodic host polling based on
    /// whether the browser window is visible.
    func setBrowserVisible(_ visible: Bool) {
        guard lastAppliedBrowserVisible != visible else { return }
        lastAppliedBrowserVisible = visible
        if isBrowserVisible != visible {
            isBrowserVisible = visible
        }
        if visible {
            startDiscovery()
            startAutoRefresh()
        } else {
            stopDiscovery()
            stopAutoRefresh()
        }
    }

    func startBrowserVisibilityIfUnreported() {
        guard lastAppliedBrowserVisible == nil else { return }
        setBrowserVisible(true)
    }

    /// Starts the pass loop, after running one pass immediately.
    func startAutoRefresh() {
        guard refreshTask == nil else { return }
        startPathWatch()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshDueHosts()
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: Self.schedulerTick)
            }
        }
    }

    func stopAutoRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        stopPathWatch()
        for (id, task) in inFlightProbes {
            task.cancel()
            probeGenerations[id, default: 0] &+= 1
        }
        inFlightProbes.removeAll()
    }

    /// Starts watching this Mac's own default path, the one reachability
    /// signal the probe cadence cannot produce for itself.
    ///
    /// A cancelled `NWPathMonitor` cannot be restarted, so each start builds a
    /// fresh one. Stopping also forgets the last report: while the list was
    /// hidden the world may have changed several times over, and
    /// ``startAutoRefresh`` already opens with a full pass, so the next report
    /// is a baseline rather than a change to act on.
    private func startPathWatch() {
        guard pathWatch == nil else { return }
        var path = ClientPath(at: refreshClock.now)
        // Opening the lid shows the window & wakes the Mac in either order.
        if let lastWokeAt { path.woke(at: lastWokeAt) }
        clientPath = path
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isUsable = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.name).sorted()
            Task { @MainActor [weak self] in
                self?.noteClientPath(isUsable: isUsable, interfaces: interfaces)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.rootbloader.serval.path-watch"))
        pathWatch = monitor
    }

    private func stopPathWatch() {
        pathWatch?.cancel()
        pathWatch = nil
        clientPath = nil
    }

    /// Asks every host again when the Mac wakes, and gives Wi-Fi time to
    /// rejoin before a miss counts.
    private func watchForWake() {
        Task { [weak self] in
            let wakes = NSWorkspace.shared.notificationCenter
                .notifications(named: NSWorkspace.didWakeNotification).map { _ in () }
            for await _ in wakes {
                guard let self else { return }
                let now = self.refreshClock.now
                self.lastWokeAt = now
                self.clientPath?.woke(at: now)
                guard self.refreshTask != nil, self.activeStream == nil else { continue }
                Task { await self.askEveryHostAgain() }
            }
        }
    }

    private func askEveryHostAgain() async {
        lastFullRaceAt.removeAll()
        await dropAllPollConnections()
        await probe(tracked, force: true)
    }

    /// Acts on a change to this Mac's own network path.
    ///
    /// While the path is gone the list stands still; see ``ClientPath``. Once it
    /// is back, or has moved to another interface, a host may be nearer or
    /// farther than the address it last answered on. So every host is asked
    /// again, at every address, over new connections.
    private func noteClientPath(isUsable: Bool, interfaces: [String]) {
        guard var path = clientPath else { return }
        let now = refreshClock.now
        let previous = path.interfaces
        let change = path.report(isUsable: isUsable, interfaces: interfaces, at: now)
        clientPath = path
        func list(_ names: [String]) -> String {
            names.isEmpty ? "none" : names.joined(separator: ", ")
        }
        switch change {
        case .none:
            return
        case .lost:
            ServalLog.event(.clientPathChanged,
                            "this Mac has no network (\(list(previous)) -> \(list(path.interfaces))); hosts keep their status for \(ClientPath.outageGrace.components.seconds) seconds")
        case .changed(let outage):
            // The outage says nothing about the hosts, so none of it counts as
            // their silence.
            missCounts.removeAll()
            lastAnswerAt = lastAnswerAt.mapValues { min($0.advanced(by: outage), now) }
            presence.networkReturned(at: now)
            let names = "\(list(previous)) -> \(list(path.interfaces))"
            guard activeStream == nil else {
                // The same reason `refreshDueHosts` stands down: the stream owns
                // the network story while it runs, and `refreshNow` at its end is
                // the full pass this change would have asked for.
                ServalLog.event(.clientPathChanged,
                                "this Mac's network path changed (\(names)) during a stream; the host list is not polled until it ends")
                return
            }
            ServalLog.event(.clientPathChanged,
                            "this Mac's network path changed (\(names)); asking every host again")
            Task { [weak self] in await self?.askEveryHostAgain() }
        }
    }

    /// One forced pass used at lifecycle boundaries where every cached row may
    /// be stale, such as returning from a stream.
    func refreshNow() async {
        guard activeStream == nil else { return }
        await probe(tracked, force: true)
    }

    /// Starts background probes for hosts whose polling cadence has elapsed.
    private func refreshDueHosts() {
        guard activeStream == nil, streamTeardown == nil else { return }
        let now = refreshClock.now
        // Two of the list's rules are about time passing, so they are applied
        // on the tick rather than when something arrives.
        if !isSilenceExcused {
            presence.prune(at: now, holding: pairingAttempt?.hostID)
        }
        publishPresence()
        Task { await mergeIdentified() }
        for host in tracked {
            guard inFlightProbes[host.id] == nil else { continue }
            let isDue: Bool
            if let last = lastProbeAt[host.id] {
                isDue = last.duration(to: now) >= probeInterval(for: host)
            } else {
                isDue = true
            }
            if isDue {
                Task { [weak self] in
                    await self?.refresh(host)
                }
            }
        }
    }

    /// Whether a miss may be this Mac's doing rather than the host's.
    private var isSilenceExcused: Bool {
        clientPath?.excusesSilence(at: refreshClock.now) ?? false
    }

    private func probeInterval(for host: HostRecord) -> Duration {
        if let session = wakeSessions[host.id], refreshClock.now < session.watchUntil {
            return Self.wakePollInterval
        }
        switch status(for: host) {
        case .unknown, .checking:
            return .zero
        case .online where missCounts[host.id, default: 0] > 0:
            return HostPollPolicy.retryInterval
        case .online, .unreachable, .networkBlocked:
            if let until = watchedUntil[host.id], refreshClock.now < until {
                return HostPollPolicy.watchedInterval
            }
            return host.id == selectedHostID
                ? HostPollPolicy.selectedInterval : HostPollPolicy.otherInterval
        }
    }

    /// Probes hosts together rather than one after another.
    private func probe(_ hosts: [HostRecord], force: Bool = false) async {
        guard !hosts.isEmpty else { return }
        let probes = hosts.map { host in Task { await self.refresh(host, force: force) } }
        for probe in probes { await probe.value }
    }

    /// Single-flight host status check.
    ///
    /// - Parameter force: Cancels any running probe for this host, drops its
    ///   pooled polling connections, and starts a fresh probe immediately.
    ///   Otherwise joins any probe already in flight for this host.
    func refresh(_ host: HostRecord, force: Bool = false) async {
        if force {
            if let existing = inFlightProbes.removeValue(forKey: host.id) {
                existing.cancel()
            }
            probeGenerations[host.id, default: 0] &+= 1
        } else if let existing = inFlightProbes[host.id] {
            await existing.value
            return
        }

        let generation = probeGenerations[host.id, default: 0] &+ 1
        probeGenerations[host.id] = generation
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performRefresh(hostID: host.id, dropConnections: force,
                                      generation: generation)
        }
        inFlightProbes[host.id] = task
        await task.value
    }

    /// Runs one `/serverinfo` probe attempt for `hostID` under `generation`.
    private func performRefresh(hostID: HostRecord.ID, dropConnections: Bool,
                                generation: UInt64) async {
        defer {
            if probeGenerations[hostID] == generation {
                inFlightProbes[hostID] = nil
                if !Task.isCancelled {
                    lastProbeAt[hostID] = refreshClock.now
                }
            }
        }

        if dropConnections {
            await dropPollConnections(for: hostID)
        }
        guard !Task.isCancelled, probeGenerations[hostID] == generation else { return }

        guard let host = tracked.first(where: { $0.id == hostID }) else { return }
        if statuses[host.id] == nil {
            statuses[host.id] = .checking
        }

        let previousStatus = status(for: host)
        let wasFailing: Bool
        switch previousStatus {
        case .unreachable, .networkBlocked: wasFailing = true
        default: wasFailing = false
        }
        let wasNetworkBlocked = previousStatus == .networkBlocked
        let wasChecking = previousStatus == .checking || previousStatus == .unknown
        let wasUsingUnpinnedFallback = unpinnedFallbackHosts.contains(host.id)
        let isQuiet = wasFailing || wasUsingUnpinnedFallback || isSilenceExcused

        // A machine with no stored record is asked at everything it advertises
        // now. It may have two network adapters, and a record holds one LAN
        // address.
        let candidates = presence.contains(hostID)
            ? presence.addresses(for: hostID) : host.addresses.probeOrder
        guard !candidates.isEmpty else {
            if !wasFailing {
                ServalLog.failure(.addressResolutionFailed, "\(host.name) has no address on record")
            }
            record(.unreachable("\(host.name) has no address on record. Remove it and add it again by address."),
                   for: host.id)
            unpinnedFallbackHosts.remove(host.id)
            return
        }

        let sawCertificateRejection = OSAllocatedUnfairLock(initialState: false)
        let sawProtocolMismatch = OSAllocatedUnfairLock(initialState: (host: Int?.none, expected: 0))
        let sawListener = OSAllocatedUnfairLock(initialState: false)
        let sawOtherMachine = OSAllocatedUnfairLock(initialState: (name: String, address: String)?.none)

        let pinnedProbe: @Sendable (String) async -> ServerInfo? = { [weak self] address in
            guard let self else { return nil }
            let client = await self.pollClient(for: host, at: address)
            let timeout = Self.pollTimeout(for: address)
            do {
                let info = try await client.serverInfo(timeout: timeout)
                if await self.isOtherMachine(info, than: host,
                                             authenticated: host.pinnedServerCertDER != nil) {
                    sawOtherMachine.withLock { $0 = (info.hostname ?? "Another PC", address) }
                    return nil
                }
                return info
            } catch {
                let taskWasCancelled = Task.isCancelled
                if reachedAListener(error) {
                    sawListener.withLock { $0 = true }
                }
                if case NvHTTPError.incompatibleHost(let spoken, let needed) = error {
                    sawProtocolMismatch.withLock { $0 = (spoken, needed) }
                }
                if case NvHTTPError.certificateRejected = error {
                    sawCertificateRejection.withLock { $0 = true }
                }
                if !taskWasCancelled,
                   case NvHTTPError.unreachable(let underlying) = error,
                   (underlying as? URLError)?.code == .cancelled {
                    sawCertificateRejection.withLock { $0 = true }
                }
                if !isQuiet, isWorthReporting(error, taskWasCancelled: taskWasCancelled) {
                    ServalLog.failure(.addressNoTLSAnswer, """
                        \(address) did not answer over TLS: \
                        \(describeProbe(error))
                        """)
                }
                return nil
            }
        }

        let probeStarted = ContinuousClock.now
        if let result = await probeCandidates(candidates, of: host, using: pinnedProbe) {
            guard !Task.isCancelled, probeGenerations[hostID] == generation else { return }
            if wasFailing || wasChecking {
                ServalLog.event(.hostAnswered,
                                "\(host.name) answered at \(result.address) "
                                + "(\(HostAddresses.scope(of: result.address))) in "
                                + "\(Self.milliseconds(since: probeStarted)) ms")
            }
            await recordOnline(result.serverInfo, respondingAddress: result.address,
                               authenticated: host.pinnedServerCertDER != nil, for: host)
            return
        }

        guard !Task.isCancelled, probeGenerations[hostID] == generation else { return }

        let wasRefused = sawCertificateRejection.withLock { $0 }
            || sawProtocolMismatch.withLock { $0.expected != 0 }

        // With no network of its own, this Mac can't tell a silent host from a
        // busy one. One miss stays on the books, so the host is asked again in
        // a second.
        if isSilenceExcused, !wasRefused, !sawListener.withLock({ $0 }),
           sawOtherMachine.withLock({ $0 }) == nil {
            missCounts[hostID] = 1
            await dropPollConnections(for: hostID)
            return
        }

        // One silence is a lost packet or a pooled connection that died. The
        // status stands while the host is asked again, a second from now, over
        // a new connection. A refusal is an answer, so it is never waved off.
        missCounts[hostID, default: 0] += 1
        if previousStatus.serverInfo != nil, !wasRefused,
           HostPollPolicy.forgives(
               misses: missCounts[hostID, default: 0],
               sinceAnswer: lastAnswerAt[hostID].map { $0.duration(to: refreshClock.now) }) {
            await dropPollConnections(for: hostID)
            return
        }

        if host.pinnedServerCertDER != nil {
            if !wasRefused, !wasFailing, !wasUsingUnpinnedFallback {
                ServalLog.failure(.addressNoneAnswered, "no address answered for \(host.name) over TLS: \(candidates.joined(separator: ", "))")
            }
        }

        if host.pinnedServerCertDER != nil, sawListener.withLock({ $0 }) {
            if let result = await HostProbe.firstResponding(candidates: candidates, probe: { [weak self] address in
                guard let self else { return nil }
                let client = await self.unpinnedClient(for: host, at: address)
                let timeout = Self.pollTimeout(for: address)
                do {
                    let info = try await client.serverInfo(timeout: timeout)
                    if await self.isOtherMachine(info, than: host, authenticated: false) {
                        sawOtherMachine.withLock { $0 = (info.hostname ?? "Another PC", address) }
                        return nil
                    }
                    return info
                } catch {
                    if case NvHTTPError.incompatibleHost(let spoken, let needed) = error {
                        sawProtocolMismatch.withLock { $0 = (spoken, needed) }
                    }
                    if !wasFailing, !wasUsingUnpinnedFallback,
                       isWorthReporting(error, taskWasCancelled: Task.isCancelled) {
                        ServalLog.failure(.addressNoUnpinnedAnswer, """
                            \(address) did not answer with an unpinned TLS connection: \
                            \(describeProbe(error))
                            """)
                    }
                    return nil
                }
            }) {
                guard !Task.isCancelled, probeGenerations[hostID] == generation else { return }
                if unpinnedFallbackHosts.insert(host.id).inserted {
                    ServalLog.failure(.certificateMismatch, "\(host.name) answers TLS at \(result.address), but its stored certificate no longer matches")
                }
                await recordOnline(result.serverInfo, respondingAddress: result.address,
                                   authenticated: false, for: host)
                return
            }
        }

        guard !Task.isCancelled, probeGenerations[hostID] == generation else { return }

        // Flush pooled polling sockets after a miss so dead connections don't linger.
        await dropPollConnections(for: host.id)
        guard !Task.isCancelled, probeGenerations[hostID] == generation else { return }

        if (!wasFailing || wasNetworkBlocked),
           let localIP = Self.localIPLiteral(in: candidates) {
            let access = await LocalNetworkAccess.check(address: localIP, port: host.port)
            guard !Task.isCancelled, probeGenerations[hostID] == generation else { return }
            if access == .denied {
                if !wasFailing {
                    ServalLog.failure(.localNetworkDenied,
                                    "local network access is denied to Serval; \(host.name) cannot be reached at \(localIP)")
                }
                record(.networkBlocked, for: host.id)
                unpinnedFallbackHosts.remove(host.id)
                return
            }
        }

        let mismatch = sawProtocolMismatch.withLock { $0 }
        if mismatch.expected != 0 {
            let spoken = mismatch.host.map(String.init) ?? "none"
            let hostIsBehind = mismatch.host.map { $0 < mismatch.expected } ?? true
            let fix = hostIsBehind ? "Update Caracal on \(host.name)." : "Update Serval on this Mac."
            if !wasFailing {
                ServalLog.failure(.hostProtocolMismatch,
                                "\(host.name) answered but speaks Caracal protocol \(spoken); Serval needs \(mismatch.expected). \(fix)")
            }
            record(.unreachable(
                "\(host.name) is running a different version of Caracal. It speaks protocol \(spoken) and Serval needs \(mismatch.expected). \(fix)"),
                   for: host.id)
            unpinnedFallbackHosts.remove(host.id)
            presence.answeredIncompatibly(hostID)
            publishPresence()
            return
        }

        if let other = sawOtherMachine.withLock({ $0 }) {
            if !wasFailing {
                ServalLog.failure(.answerFromOtherMachine,
                                  "\(other.name) answered at \(other.address), an address on record for \(host.name); its answer was ignored")
            }
            record(.unreachable(
                "\(host.name) did not answer. Its last known address, \(other.address), now belongs to \(other.name). Check that \(host.name) is awake and that Caracal is running."),
                   for: host.id)
            unpinnedFallbackHosts.remove(host.id)
            return
        }

        if !wasFailing {
            ServalLog.failure(.addressResolutionFailed,
                            "\(host.name) did not answer at \(candidates.joined(separator: ", ")) on port \(host.port)")
        }
        let places = candidates.joined(separator: ", ")
        record(.unreachable(presence.hasNeverAnswered(hostID)
            ? "\(host.name) announces Caracal on this network, but nothing answers at \(places) on port \(host.port). If the PC is on, check the router for client isolation (sometimes called AP isolation or guest mode), then the PC's firewall. If it was just turned off, it leaves this list by itself."
            : "\(host.name) did not answer at \(places) on port \(host.port). Check that the machine is awake and that Caracal is running."),
               for: host.id)
        unpinnedFallbackHosts.remove(host.id)
        presence.missed(hostID, holding: pairingAttempt?.hostID)
        publishPresence()
    }

    /// Whether an answer came from a PC other than the one a stored host is.
    ///
    /// Only a stored host has an identity to protect. A discovered row is
    /// whatever answers at the address it advertises, and ``HostPresence``
    /// sorts out two that turn out to be one machine.
    private func isOtherMachine(_ serverInfo: ServerInfo, than host: HostRecord,
                                authenticated: Bool) -> Bool {
        guard !presence.contains(host.id) else { return false }
        return host.source(of: serverInfo, authenticated: authenticated,
                           isKnownElsewhere: isKnownElsewhere(serverInfo, besides: host))
            == .otherMachine
    }

    private func isKnownElsewhere(_ serverInfo: ServerInfo, besides host: HostRecord) -> Bool {
        guard let uuid = serverInfo.uniqueID, !uuid.isEmpty else { return false }
        return hosts.contains { $0.id != host.id && $0.hostUUID == uuid }
            || presence.hasOtherMachine(uuid: uuid, besides: [host.name, host.reportedName])
    }

    nonisolated private static func pollTimeout(for address: String) -> TimeInterval {
        HostAddresses.scope(of: address) == .local
            ? NvHTTPClient.localStatusPollTimeout
            : NvHTTPClient.statusPollTimeout
    }

    private static func localIPLiteral(in candidates: [String]) -> String? {
        for candidate in candidates where HostAddresses.scope(of: candidate) == .local {
            let bare = String(candidate.prefix { $0 != "%" })
            var v4 = in_addr()
            var v6 = in6_addr()
            if bare.withCString({ inet_pton(AF_INET, $0, &v4) == 1 || inet_pton(AF_INET6, $0, &v6) == 1 }) {
                return candidate
            }
        }
        return nil
    }

    /// Files an online `/serverinfo` response for `host`, updates addresses and
    /// MAC, logs missing MACs once, and handles pairing promotion or revocation.
    private func recordOnline(_ serverInfo: ServerInfo,
                              respondingAddress: String,
                              authenticated: Bool,
                              for host: HostRecord) async {
        unpinnedFallbackHosts.remove(host.id)
        missCounts[host.id] = nil
        lastAnswerAt[host.id] = refreshClock.now
        record(.online(serverInfo), for: host.id)
        let revocation = host.revocation(
            from: serverInfo, authenticated: authenticated,
            isKnownElsewhere: isKnownElsewhere(serverInfo, besides: host))
        let mac = await captureMAC(from: serverInfo, respondingAddress: respondingAddress)
        if presence.contains(host.id) {
            await fileSighting(host.id, serverInfo: serverInfo,
                               respondingAddress: respondingAddress, mac: mac)
            return
        }
        if let updated = try? await store.record(serverInfo: serverInfo,
                                                 respondingAddress: respondingAddress,
                                                 for: host.id, mac: mac,
                                                 authenticated: authenticated) {
            adopt(updated)
        }
        let latest = allHosts.first(where: { $0.id == host.id }) ?? host
        if latest.pairState == .paired {
            if let storedMAC = latest.mac, !storedMAC.isEmpty {
                missingMACLogged.remove(host.id)
            } else if missingMACLogged.insert(host.id).inserted {
                ServalLog.event(.wakeFailed,
                                "\(latest.name) answered without a MAC address; Wake-on-LAN is unavailable until it reports one")
            }
        }
        if let revocation {
            await unpair(host, because: revocation)
            reconcileSelection()
            return
        }
        if host.pinnedServerCertDER != nil, host.pairState != .paired,
           serverInfo.pairStatus == 1,
           var updated = hosts.first(where: { $0.id == host.id }) {
            updated.pairState = .paired
            try? await save(updated)
        }
        reconcileSelection()
    }

    /// Files a host's verdict, and only when it is news.
    private func record(_ status: HostStatus, for id: HostRecord.ID) {
        if case .online = status {
            if let session = wakeSessions.removeValue(forKey: id) {
                session.deadlineTask?.cancel()
            }
        }
        guard statuses[id] != status else { return }
        statuses[id] = status
    }

    /// Which addresses a pass actually asks.
    ///
    /// A host that answered last time is asked on the address that answered,
    /// by itself. That is the whole of the idle case, and it is one request
    /// rather than one per address: racing every candidate every two seconds
    /// meant a host with a LAN address, a global v6 and a typed-in name paid
    /// three connections and three TLS handshakes a poll to learn nothing.
    ///
    /// The exception is a host that answered the long way round, on its outside
    /// address or its global IPv6 one. It is asked everywhere again every 30
    /// seconds; see ``HostPollPolicy/shouldAskEverywhere(known:candidates:sinceLast:)``.
    ///
    /// Everything else keeps the all-at-once race, which is the path that has
    /// to stay cheap when a machine has moved: walking a stale list in order
    /// costs a connect timeout per dead address, and four addresses would take
    /// most of a minute to decide a host is reachable. See
    /// ``HostProbe/firstResponding(candidates:preferenceGrace:probe:)``. The
    /// same race is what the single address falling back lands in, so a host
    /// that moved between two polls is found on this pass rather than the next
    /// one.
    private func probeCandidates(_ candidates: [String], of host: HostRecord,
                                 using probe: @escaping @Sendable (String) async -> ServerInfo?)
        async -> HostProbe.Result? {
        if case .online = status(for: host), let known = host.addresses.lastKnownGood,
           candidates.contains(known),
           !HostPollPolicy.shouldAskEverywhere(
               known: known, candidates: candidates,
               sinceLast: lastFullRaceAt[host.id].map { $0.duration(to: refreshClock.now) }) {
            if let info = await probe(known) {
                return HostProbe.Result(address: known, serverInfo: info)
            }
            return await HostProbe.firstResponding(candidates: candidates.filter { $0 != known },
                                                   probe: probe)
        }
        lastFullRaceAt[host.id] = refreshClock.now
        return await HostProbe.firstResponding(candidates: candidates, probe: probe)
    }

    /// Which address a host answers on right now, asked once at stream start.
    ///
    /// Polling settles for the address that answered rather than the best one,
    /// which is all a status dot needs. The automatic bitrate reads the same
    /// value, and no poll can know a launch is coming. So the question is asked
    /// here, in the chain that needs the answer, instead of being kept warm in
    /// the background against the chance that it might be.
    private func probeForLaunch(_ host: HostRecord) async -> HostProbe.Result? {
        let candidates = host.addresses.probeOrder
        guard !candidates.isEmpty else { return nil }
        return await HostProbe.firstResponding(candidates: candidates) { [weak self] address in
            guard let self else { return nil }
            return try? await self.client(for: host, at: address).serverInfo()
        }
    }

    /// Collapsing duplicates can retire the record the sidebar had selected,
    /// and a row can turn out to be a host that is already stored.
    private func reconcileSelection() {
        if let selectedHostID, let owner = presence.owner(of: selectedHostID) {
            self.selectedHostID = owner
        }
        guard let selectedHostID, !allHosts.contains(where: { $0.id == selectedHostID }) else { return }
        self.selectedHostID = allHosts.first?.id
    }

    /// Files an answer from a machine Bonjour found.
    ///
    /// Its uuid is what decides where it belongs. A machine nothing is stored
    /// for gets a row, in memory. One that is a stored host never shows as a
    /// second row: its live addresses go to the host's record, and the host is
    /// asked right away if it was reading as offline.
    private func fileSighting(_ id: HostRecord.ID, serverInfo: ServerInfo,
                              respondingAddress: String, mac: String?) async {
        guard let filed = presence.answered(id, serverInfo: serverInfo,
                                            at: respondingAddress, mac: mac) else { return }
        // The same PC under a new name. Its row, status and selection carry on.
        if filed != id {
            statuses[filed] = statuses.removeValue(forKey: id)
            lastAnswerAt[filed] = lastAnswerAt[id]
            if selectedHostID == id { selectedHostID = filed }
        }
        settleOwnership()
        await mergeIdentified()
        publishPresence()
        let owner = presence.owner(of: filed)
        if activeStream == nil, let host = hosts.first(where: { $0.id == owner }),
           status(for: host).serverInfo == nil {
            Task { await refresh(host, force: true) }
        }
    }

    /// Writes a record to disk and takes it out of the discovered list, which
    /// is what turns a host the Mac can merely see into one it keeps. Pairing
    /// is the only thing that does this.
    private func save(_ record: HostRecord) async throws {
        try await store.upsert(record)
        adopt(await store.all())
    }

    /// Puts a record back to unpaired after the host itself proved the pairing
    /// is gone, which is what reinstalling Caracal or clearing its client list
    /// does. The record stays; only the pairing goes.
    ///
    /// The pinned certificate is deliberately kept. Two reasons: a record that
    /// is unpaired, not manually added, and holds no certificate is exactly
    /// what `HostStore.load` throws out as an old build's discovery leftover,
    /// so clearing it here would make the host vanish from the sidebar at the
    /// next launch; and while the certificate is still on file, a TLS probe
    /// that comes back paired promotes the record again on its own, so the one
    /// case this cannot distinguish, a host whose TLS listener was merely
    /// having a bad minute behind a new-looking uuid, heals without the user
    /// doing anything. Pairing again overwrites it.
    private func unpair(_ host: HostRecord, because revocation: PairingRevocation) async {
        guard var updated = hosts.first(where: { $0.id == host.id }),
              updated.pairState == .paired else { return }
        updated.pairState = .unpaired
        try? await save(updated)
        invalidateClients(for: host.id)
        ServalLog.failure(.pairingRevoked,
                        "\(host.name) no longer recognizes this Mac: \(revocation.logDescription). Pair with it again.")
    }

    // MARK: - Pairing

    /// The only way to start a PIN pairing. It keeps the Task in the model so
    /// `cancelPairing()` can cancel it: `getservercert` is held open by the
    /// host for the full 600 s PIN timeout, and a Task nobody holds cannot be
    /// stopped, so cancelling used to leave a socket and a host-side pending
    /// pair session alive for ten minutes.
    ///
    /// Starting a pairing also cancels whatever pairing came before it, so a
    /// retry never races the attempt it replaces.
    func startPairing(with host: HostRecord) {
        pairingTask?.cancel()
        pairingTask = Task { await beginPairing(with: host) }
    }

    private func beginPairing(with host: HostRecord) async {
        guard let identity else {
            identityFailure = identityFailure
                ?? "Serval has no client certificate, so it cannot pair. Quit and reopen it to try again."
            return
        }
        // Pairing needs the host's appversion to pick the digest. Ask the TLS
        // listener without the old pin so a replaced host certificate can be
        // repaired.
        var info = status(for: host).serverInfo
        if info == nil {
            info = try? await unpinnedClient(for: host).serverInfo()
            if let info {
                record(.online(info), for: host.id)
            }
        }
        guard let info else {
            // A cancel or a restart during the serverinfo fetch means nobody is
            // waiting on this answer; putting a failure sheet up now would be a
            // dead attempt talking over a live one.
            if Task.isCancelled { return }
            var failure = PairingAttempt(hostID: host.id, hostName: host.name, pin: "")
            let message = Self.describe(
                NvHTTPError.unreachable(underlying: URLError(.cannotConnectToHost)), host: host)
            ServalLog.failure(.pairingFailed, "pairing with \(host.name) failed before the PIN: \(message)")
            failure.phase = .failed(message)
            pairingAttempt = failure
            return
        }

        let pin = PairingCrypto.generatePIN()
        // Held for the identity checks below. Matching on the host id alone is
        // not enough: cancel and retry produces two attempts for the same host,
        // and the abandoned one dies first (the host resets the old connection
        // when it replaces its pending pair session), which is exactly the
        // moment its error would land on the new attempt's sheet.
        let attempt = PairingAttempt(hostID: host.id, hostName: host.name, pin: pin)
        pairingAttempt = attempt

        #if DEBUG
        // A real host is the only source of a genuine transcript.
        let recorder: (any NvHTTPRecording)? = PairingTranscript()
        ServalLog.event(.pairingStarted, "pairing with \(host.name); the transcript follows as PAIR-010 lines")
        #else
        let recorder: (any NvHTTPRecording)? = nil
        ServalLog.event(.pairingStarted, "pairing with \(host.name)")
        #endif

        let session = PairingSession(
            address: address(for: host),
            identity: identity,
            credentials: identityStore,
            hashAlgorithm: PairingHashAlgorithm(serverInfo: info),
            recorder: recorder
        )

        do {
            let serverCertDER = try await session.pair(pin: pin)
            // The record is written whether or not this attempt still owns the
            // sheet. The handshake finished, so the host has this Mac in its
            // paired list and that certificate is the real one; throwing it
            // away would leave Serval unpaired against a host that is paired.
            // The row's addresses may have changed while the PIN was typed.
            var paired = allHosts.first(where: { $0.id == host.id }) ?? host
            paired.pairState = .paired
            paired.pinnedServerCertDER = serverCertDER
            // Saving it here is also what makes a host that was only visible on
            // the network a host this Mac keeps: the pairing is the reason to
            // write it down, and nothing before this point touches the file.
            try await save(paired)
            ServalLog.event(.pairingSucceeded, "paired with \(host.name)")
            guard pairingAttempt?.id == attempt.id else { return }
            pairingAttempt = nil
            await refresh(paired, force: true)
        } catch {
            // A cancelled attempt has no sheet to fail into, and the user
            // already knows why it stopped.
            if Task.isCancelled { return }
            guard var current = pairingAttempt, current.id == attempt.id else { return }
            let message = Self.describe(error, host: host)
            ServalLog.failure(.pairingFailed,
                            "pairing with \(host.name) failed: \(message) [\(String(describing: error))]")
            current.phase = .failed(message)
            pairingAttempt = current
        }
    }

    /// Closes the PIN sheet and drops the handshake with it. Cancelling the
    /// Task is what closes the socket: `getservercert` is outstanding until the
    /// PIN is typed, and `URLSession`'s async request honors cancellation, so
    /// without this the connection stayed up for the rest of the 600 s timeout.
    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairingAttempt = nil
    }

    /// Opens the PIN dialog for the host the add sheet queued, if any. Runs
    /// from the add sheet's `onDismiss` so the PIN sheet presents only once
    /// the add sheet is gone; asking SwiftUI to show both at once shows
    /// neither reliably.
    func startPendingPairing() {
        guard let id = pendingPairHostID else { return }
        pendingPairHostID = nil
        guard let host = allHosts.first(where: { $0.id == id }) else { return }
        startPairing(with: host)
    }

    // MARK: - Jumpstart

    /// The client half of jumpstart pairing: fetch a nonce over TLS, sign it
    /// into jumpstart.txt with the client identity, and
    /// write the file wherever the system save panel granted. Returns a
    /// sentence for the sheet when a step refuses; nil when the file is on
    /// the drive and the attempt is waiting, or when the user cancelled the
    /// panel.
    func beginJumpstart(input: String) async -> String? {
        guard let identity else {
            return "Serval has no client certificate, so it cannot pair. Quit and reopen it to try again."
        }
        guard let parsed = HostAddressParser.parse(input) else {
            return "That is not an address Serval can use. Try a name like gamepc or an IP like 192.168.1.43."
        }
        guard parsed.port == nil || parsed.port == CaracalProtocol.apiPort else {
            return "Caracal uses fixed port 9411. Enter the address without a different port."
        }
        let port = CaracalProtocol.apiPort

        // A jumpstart for a machine that is already paired is a contradiction
        // by design, so refuse before fetching a nonce. An address already on
        // a record needs no request. A Bonjour hostname may share no literal
        // with the service advertisement's resolved IP, so ask serverinfo for
        // the host UUID before deciding it is a new machine.
        //
        // A paired host that is offline settles nothing: the router may have
        // given its address to the machine being added.
        var directMatch = matchedHostRecord(for: parsed.host)
        if let existing = directMatch, existing.pairState == .paired {
            guard status(for: existing).serverInfo == nil else {
                return "\(existing.name) is already added and paired with this Mac, so there's nothing for a jumpstart to do."
            }
            directMatch = nil
        }

        let client = NvHTTPClient(address: HostAddress(host: parsed.host),
                                  credentials: nil, pinnedServerCertDER: nil)
        let identifyingInfo: ServerInfo?
        if directMatch == nil {
            do {
                identifyingInfo = try await client.serverInfo(timeout: Self.enteredAddressTimeout)
            } catch let error as NvHTTPError {
                // A dead address cannot answer /jumpstart either. The old path
                // discarded this failure and immediately waited through a
                // second full request timeout for the same machine.
                if case .unreachable = error {
                    return Self.describeJumpstart(error, host: parsed.host, port: port)
                }
                // A stock Sunshine serverinfo is intentionally incompatible,
                // but /jumpstart can answer 404 and give the useful Caracal-
                // only explanation below. Keep that endpoint authoritative for
                // every failure other than reachability.
                identifyingInfo = nil
            } catch {
                identifyingInfo = nil
            }
        } else {
            identifyingInfo = nil
        }
        if var existing = matchedHostRecord(for: parsed.host, serverInfo: identifyingInfo),
           existing.pairState == .paired {
            // Keep the proven alias so every later path recognizes it without
            // another identity request. This is the same filing manual Add
            // performs when a new address reports a UUID already on disk.
            existing.addresses.absorb(parsed.host)
            try? await save(existing)
            return "\(existing.name) is already added and paired with this Mac, so there's nothing for a jumpstart to do."
        }

        let reply: JumpstartNonceReply
        do {
            reply = try await client.jumpstartNonce(
                clientCertificatePEM: identity.certificatePEM,
                timeout: Self.enteredAddressTimeout)
        } catch {
            return Self.describeJumpstart(error, host: parsed.host, port: port)
        }

        let file: JumpstartFile
        do {
            file = try JumpstartFile.make(nonce: reply.nonce, identity: identity)
        } catch {
            return "Serval could not sign the file with its client key. \(error.localizedDescription)"
        }

        // The system save panel is deliberately the drive picker: it lists
        // the drives, cannot format anything, and is the only route a
        // sandboxed app has to write outside its container anyway.
        guard let url = await Self.presentJumpstartPanel() else { return nil }
        guard url.lastPathComponent == JumpstartFile.fileName else {
            return "Caracal looks for one exact name, jumpstart.txt, at the top level of the drive. Keep the name the panel offers."
        }
        let directory = url.deletingLastPathComponent().resolvingSymlinksInPath()
        guard let mount = JumpstartVolume.mount(forPath: directory.path) else {
            return "Serval could not tell what filesystem that location uses, so it did not write. Pick the drive itself in the panel."
        }
        if let refusal = Self.filesystemRefusal(type: mount.filesystemType) {
            return refusal
        }
        guard directory.path == mount.point else {
            return "jumpstart.txt has to sit at the top level of the drive, not inside a folder; Caracal checks only there."
        }
        do {
            try file.serialized.write(to: url)
        } catch {
            return "Could not write jumpstart.txt to that drive. \(error.localizedDescription)"
        }

        // Pin the host certificate from the nonce reply now, the way PIN
        // pairing pins getservercert's. The record stays unpaired until the
        // host, having read the drive, answers over TLS.
        //
        // A pin a pairing earned is never replaced, which is what the
        // `.paired` check keeps. Anything on an unpaired record is not that:
        // either an earlier jumpstart put it there, or `unpair` kept it after
        // the host stopped recognizing this Mac. Reinstalling Caracal issues a
        // new CA, so that kept certificate is stale, and holding on to it
        // would pin every request below to a certificate the host no longer
        // presents. The poll would then fail its TLS check against a host that
        // is answering and has already read the drive, and because the poll
        // discards its errors it would wait forever without saying why.
        var record = matchedHostRecord(for: parsed.host, serverInfo: identifyingInfo)
            ?? HostRecord(name: parsed.host,
                          addresses: HostAddresses(manual: parsed.host),
                          port: port,
                          manuallyAdded: true)
        // A UUID match found through a Bonjour alias must carry that alias
        // into the saved record, or the next Jumpstart would miss it again.
        record.addresses.absorb(parsed.host)
        if let identifyingInfo {
            record.absorb(serverInfo: identifyingInfo, respondingAddress: parsed.host)
        }
        if record.pairState != .paired {
            record.pinnedServerCertDER = reply.serverCertDER
        }
        try? await save(record)
        selectedHostID = record.id
        jumpstartAttempt = JumpstartAttempt(hostID: record.id, hostName: record.name,
                                            driveURL: URL(fileURLWithPath: mount.point))
        startJumpstartPoll(hostID: record.id)
        return nil
    }

    /// Ejects the drive jumpstart.txt was written to, so it can be unplugged
    /// for the walk to the host without the disk-not-ejected-properly warning.
    ///
    /// The file is written and closed before the sheet offers this, so an
    /// eject here is the same as one in the Finder and cannot lose the write.
    /// It needs no entitlement of its own: the unmount is done by
    /// `diskarbitrationd`, not by this process, which is why it works from
    /// inside the sandbox.
    ///
    /// The unmount runs off the main actor. A drive that has spun down, or one
    /// with a file still open on it, can take seconds to answer, and the sheet
    /// has a live spinner on it that should keep turning while it does.
    func ejectJumpstartDrive() async {
        guard let attempt = jumpstartAttempt, !attempt.driveEjected,
              let url = attempt.driveURL else { return }
        let failure = await Task.detached {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: url)
                return String?.none
            } catch {
                return error.localizedDescription
            }
        }.value
        // The walk is long enough for the attempt to have ended or been
        // replaced while this was in flight; only the one that asked is
        // written back.
        guard var current = jumpstartAttempt, current.hostID == attempt.hostID else { return }
        if let failure {
            current.ejectFailure = failure
        } else {
            current.driveEjected = true
            current.ejectFailure = nil
        }
        jumpstartAttempt = current
    }

    /// Jumpstarts a host that is already on screen: the same flow as the typed
    /// address, with the address taken from the record instead.
    ///
    /// The waiting and paired steps live in the add sheet, so a started
    /// attempt opens that sheet on the step it is already showing rather than
    /// on its entry form. Only one sheet is ever up, which is what keeps this
    /// from racing the add sheet for the screen. A refusal has no sheet to
    /// land in and becomes an alert instead.
    func beginJumpstart(for host: HostRecord) async {
        let failure = await beginJumpstart(input: address(for: host).host)
        if let failure {
            jumpstartFailure = failure
        } else if jumpstartAttempt != nil {
            // nil with no attempt means the save panel was cancelled, which is
            // not something to report back.
            addHostPresented = true
        }
    }

    func dismissJumpstartFailure() {
        jumpstartFailure = nil
    }

    /// The record a typed address refers to. A direct name or address match is
    /// free; a serverinfo UUID also joins a Bonjour hostname to the service
    /// instance that discovery recorded under its resolved IP.
    /// Discovered rows count, so jumpstarting a machine already on the network
    /// pairs the row on screen instead of making a second one beside it.
    private func matchedHostRecord(for host: String, serverInfo: ServerInfo? = nil) -> HostRecord? {
        allHosts.first { $0.matches(address: host, serverInfo: serverInfo) }
    }

    /// Quietly asks the host over TLS until it recognizes this client. TLS
    /// with the pinned certificate only succeeds once the host has read the
    /// drive and paired, so a good answer is the completion signal. Every 3
    /// seconds, no status churn in the sidebar.
    ///
    /// The same tick asks the host what it did with the file, because success
    /// is not the only ending. A refused file used to look exactly like a
    /// drive still in a pocket: both leave this loop running until the user
    /// gives up. A host too old to answer that route 404s and the loop carries
    /// on waiting, which is the behaviour this had before.
    private func startJumpstartPoll(hostID: HostRecord.ID) {
        jumpstartPollTask?.cancel()
        jumpstartPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                guard let host = self.allHosts.first(where: { $0.id == hostID }) else { return }
                if let info = try? await self.client(for: host).serverInfo(), info.pairStatus == 1 {
                    await self.finishJumpstart(hostID: hostID)
                    return
                }
                guard let identity = self.identity,
                      let status = try? await self.client(for: host)
                          .jumpstartStatus(clientCertificatePEM: identity.certificatePEM) else { continue }
                if case .rejected(let reason) = status.state {
                    self.failJumpstart(hostID: hostID, reason: reason)
                    return
                }
            }
        }
    }

    /// Ends the attempt with the host's reason. The host record and its pinned
    /// certificate stay exactly as `endJumpstart` leaves them: a refusal is
    /// this file being spent, not this host being wrong.
    private func failJumpstart(hostID: HostRecord.ID, reason: JumpstartStatusReply.Reason) {
        guard var attempt = jumpstartAttempt, attempt.hostID == hostID else { return }
        attempt.phase = .refused(Self.jumpstartRefusalText(reason))
        jumpstartAttempt = attempt
    }

    /// What the sheet says for each refusal the host reports. Every one names
    /// what the host did and what to do next, and none of them says "nonce":
    /// the user picked a drive and pressed a button, and the fix is always to
    /// write a fresh file.
    private static func jumpstartRefusalText(_ reason: JumpstartStatusReply.Reason) -> String {
        switch reason {
        case .badSignature:
            return "The host read jumpstart.txt and refused it: the signature didn't match this Mac's key. That file is spent either way, so run Jumpstart again to write a fresh one."
        case .staleNonce:
            return "The host read jumpstart.txt and refused it: it's left over from an earlier attempt. Run Jumpstart again and write a fresh file to the drive."
        case .noLiveNonce:
            return "The host read jumpstart.txt and refused it: nothing was waiting for it. A jumpstart file works once and expires 120 minutes after it's written. Run Jumpstart again."
        case .unspecified:
            return "The host read jumpstart.txt and refused it, for a reason this version of Serval has no wording for. The host's own log says which. Run Jumpstart again to write a fresh file."
        }
    }

    private func finishJumpstart(hostID: HostRecord.ID) async {
        if var host = allHosts.first(where: { $0.id == hostID }), host.pairState != .paired {
            host.pairState = .paired
            try? await save(host)
        }
        if var attempt = jumpstartAttempt, attempt.hostID == hostID {
            attempt.phase = .paired
            jumpstartAttempt = attempt
        }
        if let updated = allHosts.first(where: { $0.id == hostID }) {
            await refresh(updated, force: true)
        }
    }

    /// Ends the attempt UI and stops the quiet poll. The host record and its
    /// pinned certificate stay: if the drive reaches the host later anyway,
    /// the next refresh sees the TLS answer and files the pairing.
    func endJumpstart() {
        jumpstartPollTask?.cancel()
        jumpstartPollTask = nil
        jumpstartAttempt = nil
    }

    private static func presentJumpstartPanel() async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = JumpstartFile.fileName
        panel.message = "Pick the USB drive. Nothing on it is erased; one file is added, at the top level."
        panel.prompt = "Write"
        panel.canCreateDirectories = false
        panel.showsTagField = false
        if let removable = FileManager.default
            .mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsRemovableKey],
                               options: [.skipHiddenVolumes])?
            .first(where: { (try? $0.resourceValues(forKeys: [.volumeIsRemovableKey]))?.volumeIsRemovable == true }) {
            panel.directoryURL = removable
        }
        return await panel.begin() == .OK ? panel.url : nil
    }

    /// The formats refused by name, checked before the write. exFAT and
    /// FAT32 pass: they are what both macOS and Windows write natively.
    private static func filesystemRefusal(type: String) -> String? {
        switch type {
        case "apfs":
            return "That volume is APFS, which Windows can't read, so the host would never see the file. Use an exFAT or FAT32 drive; a stick sold pre-formatted for Windows is already one of those."
        case "hfs":
            return "That volume is HFS+, which Windows can't read, so the host would never see the file. Use an exFAT or FAT32 drive."
        case "ntfs":
            return "That volume is NTFS, which this Mac reads but can't write, so the save would fail. Use an exFAT or FAT32 drive."
        default:
            return nil
        }
    }

    /// Jumpstart's own error sentences. The nonce fetch is the one step with
    /// failure modes the generic describe cannot name usefully: a host
    /// without the endpoint answers 404, and a full nonce store answers 503.
    private static func describeJumpstart(_ error: any Error, host: String, port: UInt16) -> String {
        guard let error = error as? NvHTTPError else {
            return "\(host): \(error.localizedDescription)"
        }
        switch error {
        case .serverError(404, _):
            return "\(host) answered, but it has no jumpstart endpoint. Jumpstart is a Caracal feature; stock Sunshine and GeForce Experience pair with a PIN only."
        case .serverError(503, _):
            return "\(host) is already holding its limit of 16 pending jumpstart requests and refused another. Each one dies 120 minutes after it was issued; wait one out."
        case .unreachable:
            return "\(host) did not answer on port \(port). Check that the machine is awake, that Caracal is running, and that the address is right."
        case .serverError(let code, let message):
            return "\(host) refused the jumpstart request with status \(code)\(message.map { ", \($0)" } ?? "")."
        case .certificateRejected:
            return "\(host) answered, but with a certificate that is not the one Serval pinned. Pair with it again."
        case .incompatibleHost(let spoken, let needed):
            return "\(host) is running a different version of Caracal: it speaks protocol \(spoken.map(String.init) ?? "none") and Serval needs \(needed)."
        case .malformedResponse, .replyTooLarge, .unpaired:
            return "\(host) sent a reply Serval could not read. That address may belong to something other than a Caracal host."
        }
    }

    func dismissIdentityFailure() {
        identityFailure = nil
    }

    // MARK: - Streaming

    /// Opens the host's desktop stream.
    ///
    /// The controller goes on screen first, so the click gets the connecting
    /// screen at once, and everything that waits on the host runs behind it in
    /// ``prepareLaunch(for:)``. The other way round, a Connect pressed while
    /// Caracal is restarting leaves the browser unchanged for seconds while the
    /// host is asked, which looks like a button that does nothing.
    func stream(on host: HostRecord, startInFullscreen: Bool? = nil) {
        // `activeStream` is set below before anything suspends, so it is the
        // whole duplicate guard. A separate flag used to cover the gap when
        // the controller was only made after the host had answered.
        if let current = activeStream {
            if !current.phase.isStreaming, !current.phase.isEnded {
                ServalLog.event(.duplicateStartRefused,
                                "a start for \(host.name) arrived while another was still connecting; ignored")
            }
            return
        }
        // The display the window is on as Connect is pressed, which is the
        // one the user is looking at. Read here rather than after the host
        // has answered: that wait can run to seconds, and focus moving to
        // another display in the meantime must not move the stream with it.
        let display = StreamPreferences.shared.streamDisplay()
        // What was last known. `prepareLaunch` replaces it before the
        // controller sends the host anything.
        let provisional = launchPlan(for: host, address: address(for: host).host,
                                     scope: host.addresses.scope, initialRoute: nil,
                                     display: display, provisional: true)
        let controller = StreamController(host: host, plan: provisional,
                                          preparation: { [weak self] display in
                                              await self?.prepareLaunch(for: host,
                                                                        display: display)
                                          },
                                          replan: { [weak self] plan, display in
                                              self?.replan(plan, for: host,
                                                           display: display) ?? plan
                                          },
                                          startInFullscreen: startInFullscreen)
        // A held Command-W means the same thing as Stop Streaming.
        controller.onHoldStopStream = { [weak self] in
            self?.endStream(stopHostSession: true)
        }
        browserFrameNeedsReset = true
        activeStream = controller
        ServalLog.event(.hostRequest, "Connect to \(host.name): connecting screen up, asking the host")
        // `begin()` reads live host state itself. Deciding launch-versus-resume
        // out here from a cached serverinfo is what made the first attempt
        // after opening the app fail while the retry succeeded.
        Task { await controller.begin() }
    }

    /// Plays the saved clip in the stream window as if a host were sending it.
    func playClip(startInFullscreen: Bool? = nil) async throws -> StreamClip {
        let preferences = StreamPreferences.shared
        guard preferences.advancedProfiling else { throw ServalIntentError.needsAdvancedProfiling }
        guard activeStream == nil else { throw ServalIntentError.alreadyStreaming }
        guard StreamClip.isSaved else { throw ServalIntentError.noClip }
        let clip = try await Task.detached { try StreamClip(contentsOf: StreamClip.defaultURL) }.value
        await streamTeardown?.value
        guard activeStream == nil else { throw ServalIntentError.alreadyStreaming }

        let plan = StreamController.LaunchPlan(
            // Never contacted. The controller holds a client either way.
            client: NvHTTPClient(address: HostAddress(host: "127.0.0.1"),
                                 credentials: nil, pinnedServerCertDER: nil),
            settings: StreamSettings(width: clip.width, height: clip.height,
                                     fps: clip.framesPerSecond,
                                     supportedVideoFormats: clip.format,
                                     requestsHDR: !clip.format.isDisjoint(with: .any10Bit)),
            networkScope: .local, bitrateScope: .local, bitrateIsAutomatic: false,
            initialRoute: nil, display: preferences.streamDisplay())
        let controller = StreamController(host: HostRecord(name: "Saved Clip"), plan: plan,
                                          clip: clip, startInFullscreen: startInFullscreen)
        controller.onHoldStopStream = { [weak self] in
            self?.endStream(stopHostSession: true)
        }
        browserFrameNeedsReset = true
        activeStream = controller
        Task { await controller.begin() }
        return clip
    }

    /// Saves the next few seconds of the running stream for ``playClip(startInFullscreen:)``.
    func recordClip(seconds: Int = 5) async throws -> StreamClip {
        guard StreamPreferences.shared.advancedProfiling else {
            throw ServalIntentError.needsAdvancedProfiling
        }
        guard let stream = activeStream else { throw ServalIntentError.noActiveStream }
        return try await stream.recordClip(seconds: seconds)
    }

    /// What a start has to learn before it sends the host anything, run by the
    /// controller with its connecting screen up. Nil when no address answered,
    /// which the controller reports as a failed start.
    private func prepareLaunch(for host: HostRecord,
                               display: StreamPreferences.StreamDisplay) async -> StreamController.LaunchPlan? {
        // The previous session's teardown, if one is still running. This is
        // the wait `endStream` no longer makes the user sit through, moved
        // to the one place it has to happen: the core will refuse a start
        // while the old connection still holds its slot.
        if let teardown = streamTeardown {
            let waited = ContinuousClock.now
            await teardown.value
            ServalLog.event(.hostRequest, "waited \(Self.milliseconds(since: waited)) ms for the last stream's teardown")
        }
        // Fresh serverinfo before the settings are built. The codec mask feeds
        // the format and HDR negotiation. The cached one can be empty right
        // after a previous stream, and scms=0 turns an HDR-auto request into
        // plain 8-bit SDR. Same problem, other half, as the
        // launch-versus-resume note in `stream(on:)`.
        //
        // Every address is asked, not just the one that answered the last
        // poll. Which address answers decides the scope, and the scope
        // picks the automatic bitrate, so a host that answered once on its
        // global v6 because its LAN address was a moment late would
        // otherwise stream at the away-from-home bitrate over a wired LAN.
        // A background poll cannot know when that matters; a launch does,
        // and one race here costs nothing next to the stream it precedes.
        let probed = ContinuousClock.now
        guard let launch = await probeForLaunch(host) else {
            // Every address has had its full timeout by now. Going on to
            // launch at the cached one only asked the same question again.
            ServalLog.failure(.addressNoneAnswered,
                              "\(host.name) did not answer at \(host.addresses.probeOrder.joined(separator: ", ")) "
                              + "within \(Self.milliseconds(since: probed)) ms")
            record(.unreachable("""
                \(host.name) did not answer at any of its addresses. Check that the \
                PC is awake and that Caracal is running.
                """), for: host.id)
            return nil
        }
        await recordOnline(launch.serverInfo, respondingAddress: launch.address,
                           authenticated: host.pinnedServerCertDER != nil, for: host)
        ServalLog.event(.hostAnswered,
                        "\(host.name) answered at \(launch.address) "
                        + "(\(HostAddresses.scope(of: launch.address))) in \(Self.milliseconds(since: probed)) ms")
        let initialRoute = StreamPreferences.shared.applyRemoteBitrateOnWifi
            ? await StreamRouteCheck.currentRoute()
            : nil
        // The address that just answered, so the session connects where the
        // bitrate decision was made rather than somewhere else. The display
        // is read again only if it was unplugged during the wait.
        return launchPlan(for: host, address: launch.address,
                          scope: HostAddresses.scope(of: launch.address),
                          initialRoute: initialRoute,
                          display: display.screen == nil
                              ? StreamPreferences.shared.streamDisplay() : display)
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return Int(elapsed.components.seconds * 1000
            + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func launchPlan(for host: HostRecord, address: String, scope: NetworkScope,
                            initialRoute: StreamRouteCheck.Route?,
                            display: StreamPreferences.StreamDisplay,
                            provisional: Bool = false) -> StreamController.LaunchPlan {
        // The address still decides whether the host is local or remote.
        // This option changes only which bitrate ceiling is used.
        let bitrateScope: NetworkScope = initialRoute?.isOnWifi == true ? .remote : scope
        return StreamController.LaunchPlan(
            client: client(for: host, at: address),
            settings: streamSettings(for: host, scope: scope, bitrateScope: bitrateScope,
                                     display: display, recordsNegotiation: !provisional),
            networkScope: scope,
            bitrateScope: bitrateScope,
            bitrateIsAutomatic: StreamPreferences.shared.bitrateIsAutomatic(for: bitrateScope),
            initialRoute: initialRoute,
            display: display)
    }

    /// The plan a Reconnect runs on: the address and scope the first attempt
    /// settled, with the settings built again for `display`.
    ///
    /// Docking or undocking between attempts is the case this is for. A
    /// stream started on a laptop panel and reconnected after the window has
    /// moved to an ultrawide asks for the ultrawide's size, refresh and HDR,
    /// and anything changed in Settings since the last attempt comes with it.
    private func replan(_ plan: StreamController.LaunchPlan, for host: HostRecord,
                        display: StreamPreferences.StreamDisplay) -> StreamController.LaunchPlan {
        var replanned = plan
        replanned.settings = streamSettings(for: host, scope: plan.networkScope,
                                            bitrateScope: plan.bitrateScope,
                                            display: display)
        replanned.bitrateIsAutomatic = StreamPreferences.shared
            .bitrateIsAutomatic(for: plan.bitrateScope)
        replanned.display = display
        return replanned
    }

    func endStream(stopHostSession: Bool) {
        guard let stream = activeStream else { return }
        guard !stream.userRequestedEnd else { return }
        let ending = stream.host.id
        // Cancel any in-flight poll; a fresh probe follows once teardown settles.
        if let existing = inFlightProbes.removeValue(forKey: ending) {
            existing.cancel()
        }
        probeGenerations[ending, default: 0] &+= 1
        // A host whose video was arriving when the user stopped is online, so
        // its row & controls stay up while that probe runs. Checking swapped
        // them for a spinner card & rebuilt them when the reply landed, which
        // stalled the closing resize for 21 to 33 ms. After a stream that
        // dropped, stalled or never started, nothing is known: Checking.
        let isAnswering = stream.phase.isStreaming && !stream.isInterrupted
            && statuses[ending]?.serverInfo != nil
        if !stream.isPlayingClip, !isAnswering { record(.checking, for: ending) }

        let teardown = stream.stop(stopHostSession: stopHostSession)
        activeStream = nil
        stream.relinquishWindowToBrowser()
        if browserFrameNeedsReset, let window = browserWindow {
            resetBrowserWindowFrame(on: window, animated: false)
        }
        endingHostID = ending
        // So a quit landing in the gap this change opened, after the browser is
        // back but before the session has finished, waits for it rather than
        // killing the host cancel mid-flight.
        AppDelegate.pendingTeardown = { [weak self] in self?.streamTeardown }
        // A stream stopped while the one before it is still tearing down
        // replaces `streamTeardown`: Connect on another host waits in
        // `prepareLaunch` for the old teardown, and stopping it there ends it
        // at once. This task chains behind the old one so the new reference
        // covers both, and the serial keeps the older body, which finishes
        // first, from clearing the newer teardown's reference and ending host.
        streamTeardownSerial &+= 1
        let serial = streamTeardownSerial
        let previousTeardown = streamTeardown
        streamTeardown = Task {
            await previousTeardown?.value
            await teardown.value
            guard streamTeardownSerial == serial else { return }
            if endingHostID == ending { endingHostID = nil }
            streamTeardown = nil
        }
        // One post-teardown probe pass across all hosts with fresh polling
        // connections once the core and host session have finished closing.
        Task { [weak self] in
            await teardown.value
            guard let self, self.activeStream == nil else { return }
            await self.dropAllPollConnections()
            if self.isBrowserVisible {
                self.startDiscovery()
                self.startAutoRefresh()
            }
            await self.refreshNow()
        }
    }

    /// Ends the stream and returns once teardown has finished, so a caller
    /// that reads the session summary in its next step — the Stop Stream
    /// intent, a `serval://stop` script — finds this session's record rather
    /// than the one before it. The browser keeps using ``endStream(stopHostSession:)``,
    /// which hands the wait to the next launch instead of the click.
    func endStreamSettled(stopHostSession: Bool) async {
        endStream(stopHostSession: stopHostSession)
        await streamTeardown?.value
    }

    /// What to ask the host for: the saved preferences, limited to what the
    /// host and this Mac share.
    private func streamSettings(for host: HostRecord, scope: NetworkScope,
                                bitrateScope: NetworkScope,
                                display: StreamPreferences.StreamDisplay,
                                recordsNegotiation: Bool = true) -> StreamSettings {
        let preferences = StreamPreferences.shared
        let hostFormats = VideoFormat.supportedByHost(
            serverCodecModeSupport: status(for: host).serverInfo?.serverCodecModeSupport ?? 0)
        // HDR AUTO: engage only when the display reports EDR headroom and
        // the host can send a 10-bit codec, by design. The
        // toggle overrides. `VideoFormatNegotiation` is the one place that
        // decision lives; here we only supply the display's capability, read
        // from the display the stream is sized for, the same one the size,
        // frame rate and refresh rate below come from. Every one of them
        // takes this screen rather than reading one of its own, so they
        // cannot describe two different displays.
        let targetScreen = display.screen ?? preferences.targetScreen
        // Auto reads potential headroom. Current headroom cannot decide it:
        // macOS keeps current near 1.0 until EDR content is already on screen,
        // so auto could never ask, because nothing shows EDR until auto asks. A
        // wrong HDR request is cheap: SDR-in-2020 frames tag truthfully and
        // render as SDR, and the display layer's EDR opt-in works, so it
        // degrades to a correct SDR picture instead of a stretched one. The
        // host still decides what it sends; asking costs nothing when the
        // answer is SDR. The floor sits just above 1 because an SDR-only panel
        // reports potential at or a whisker over 1.
        let displaySupportsHDR = preferences.resolveDisplayHDRCapability(targetScreen)
        // Recorded for the plan a stream runs on, not the provisional one made
        // as Connect is pressed from cached serverinfo.
        if recordsNegotiation {
            StreamDiagnostics.recordNegotiation([
                "t": Int(Date().timeIntervalSince1970),
                "hdrMode": String(describing: preferences.hdrMode),
                "screen": targetScreen?.localizedName ?? "nil",
                // How `screen` was picked: the display the window is on, the one
                // picked in Settings, or the focused one when there is no window.
                "screenSource": display.source.rawValue,
                "potential": targetScreen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? -1,
                "current": targetScreen?.maximumExtendedDynamicRangeColorComponentValue ?? -1,
                "reference": targetScreen?.maximumReferenceExtendedDynamicRangeColorComponentValue ?? -1,
                "displaySupportsHDR": displaySupportsHDR,
                "scms": status(for: host).serverInfo?.serverCodecModeSupport ?? 0,
                // `potential` is what tracks the System Settings HDR toggle:
                // measured on one display with one toggle, 9.9349 on and exactly
                // 1.0000 off. It is not the panel's fixed capability. `csIsHDR`
                // is recorded only for comparison: it reads false with EDR
                // clearly engaged, because CGDisplayCopyColorSpace returns the
                // monitor's Display P3 profile rather than an HDR colour space.
                "csIsHDR": (targetScreen?.displayID).map { CGDisplayCopyColorSpace($0).isHDR() } ?? false,
                "csName": (targetScreen?.displayID).flatMap { CGDisplayCopyColorSpace($0).name as String? } ?? "nil",
                // The SDR white level Caracal Color asks the host for in HDR,
                // as this screen's brightness stands now. `HDR-P03` has the
                // one the launch sent.
                "sdrWhiteNits": preferences.caracalColorWhiteLevel(
                    requestsHDR: preferences.hdrMode != .off, screen: targetScreen)?.nits ?? 0,
            ])
        }
        let negotiation = VideoFormatNegotiation.request(
            hostFormats: hostFormats,
            decoderFormats: VideoToolboxRenderer.supportedFormats,
            displaySupportsHDR: displaySupportsHDR,
            hdrMode: preferences.hdrMode,
            yuv444: preferences.requestsYUV444,
            codec: preferences.codecPreference)
        // Two different numbers that are easy to confuse. `fps` is what the
        // host is asked to encode at, which is the user's choice. The refresh
        // rate is what the target display can actually present, which the host
        // uses for pacing; sending 0 there told it nothing at all. It comes from
        // the display the stream is going to, so a ProMotion or 240 Hz panel is
        // paced at its own rate rather than the main screen's.
        let refreshHz = targetScreen?.maximumFramesPerSecond ?? 60
        // Either the size the user picked or, when the stream follows the
        // display, the most pixels the target display can actually show: the
        // smaller of its panel grid and the framebuffer macOS draws into it.
        // Windowed and fullscreen ask for the same thing, and a window smaller
        // than the picture scales it, the way every other video on the Mac does.
        let resolution = preferences.captureResolution(on: targetScreen)
        return StreamSettings(width: resolution.width,
                              height: resolution.height,
                              // Read at every attempt, so a launch or a Reconnect
                              // after docking a different monitor or changing its
                              // refresh rate asks for what that display shows now.
                              // A running session keeps its rate.
                              fps: preferences.effectiveFramesPerSecond(on: targetScreen),
                              bitrateKbps: preferences.bitrateKbps(for: bitrateScope,
                                                                   on: targetScreen),
                              audioConfiguration: preferences.audioConfiguration,
                              supportedVideoFormats: negotiation.formats.isEmpty ? .h264 : negotiation.formats,
                              clientRefreshRateX100: refreshHz * 100,
                              streamingRemotely: scope == .remote ? .remote : .local,
                              requestsHDR: negotiation.hdr)
    }

    // MARK: - Hosts

    /// Adds a host the user typed in for PIN pairing, and refuses to store
    /// anything the host does not back up. Parsing rejects a malformed entry
    /// like `192.` before any network call. Identity is resolved next, the
    /// way.7 set out: an address and port already on a record refuses
    /// without touching the network, and an address whose serverinfo answers
    /// with a uniqueid already on record refuses too, with the new address
    /// filed under the record that owns it. Then the address has to answer:
    /// the manual PIN path needs the host online anyway, so a serverinfo
    /// probe is the reachability gate, and an address that does not respond
    /// is refused with nothing stored, rather than left as a record that sits
    /// unreachable. A host that answers as a machine nobody knows becomes a
    /// record and is handed back for the PIN dialog. Typing the address of a
    /// host Bonjour has already found is not an error and does not make a
    /// second row: it selects the one on screen and goes to the PIN.
    func addHost(input: String) async -> AddHostOutcome {
        guard let parsed = HostAddressParser.parse(input) else {
            return .rejected("That is not an address Serval can use. Try a name like gamepc or an IP like 192.168.1.43.")
        }
        guard parsed.port == nil || parsed.port == CaracalProtocol.apiPort else {
            return .rejected("Caracal uses fixed port 9411. Enter the address without a different port.")
        }
        let port = CaracalProtocol.apiPort

        // Reuse the existing row. A discovered host opens the pairing PIN,
        // while a saved host is already paired.
        if let existing = discoverable.first(where: {
            $0.port == port && $0.addresses.candidates.contains(parsed.host)
        }) {
            selectedHostID = existing.id
            return .readyToPair(existing)
        }
        let atAddress = hosts.first {
            $0.port == port && $0.addresses.candidates.contains(parsed.host)
        }
        if let atAddress, status(for: atAddress).serverInfo != nil {
            selectedHostID = atAddress.id
            return .rejected("\(atAddress.name) is already added at that address.")
        }

        // Ask the address who it is before anything exists to duplicate, and
        // require an answer. The first TLS request is deliberately unpinned;
        // the pairing transcript proves and pins the certificate. A refused
        // or malformed probe means
        // nothing gets stored: this is what stops a dead or bogus entry from
        // becoming a host that never answers.
        let probe = NvHTTPClient(address: HostAddress(host: parsed.host),
                                 credentials: nil, pinnedServerCertDER: nil)
        let info: ServerInfo
        do {
            info = try await probe.serverInfo(timeout: Self.enteredAddressTimeout)
        } catch {
            if let atAddress {
                selectedHostID = atAddress.id
                return .rejected("\(atAddress.name) is already added at that address, and isn't answering.")
            }
            return .rejected(Self.describeManualAdd(error, host: parsed.host, port: port))
        }

        // A saved host that is offline may have had this address before the
        // router gave it to the PC that just answered.
        if let atAddress, !isOtherMachine(info, than: atAddress, authenticated: false) {
            selectedHostID = atAddress.id
            return .rejected("\(atAddress.name) is already added at that address.")
        }

        if let uniqueID = info.uniqueID,
           let known = discoverable.first(where: { $0.hostUUID == uniqueID }),
           let row = presence.file(address: parsed.host, for: known.id) {
            // The same machine, reached by an address its advertisement did not
            // carry. File the address on the row that is already on screen and
            // go and pair it; still nothing written to disk.
            publishPresence()
            selectedHostID = row.id
            return .readyToPair(row)
        }

        if let uniqueID = info.uniqueID,
           var owner = hosts.first(where: { $0.hostUUID == uniqueID }) {
            owner.addresses.absorb(parsed.host)
            try? await save(owner)
            selectedHostID = owner.id
            return .rejected("\(owner.name) is already added; this address now belongs to it.")
        }

        let record = HostRecord(name: parsed.host,
                                hostUUID: info.uniqueID,
                                addresses: HostAddresses(manual: parsed.host),
                                port: port,
                                manuallyAdded: true)
        try? await save(record)
        selectedHostID = record.id
        // The probe already proved the host is up; file its status, addresses
        // and MAC immediately.
        await recordOnline(info, respondingAddress: parsed.host,
                           authenticated: false, for: record)
        return .readyToPair(record)
    }

    /// The reachability probe's failure sentences for the manual add.
    private static func describeManualAdd(_ error: any Error, host: String, port: UInt16) -> String {
        guard let error = error as? NvHTTPError else {
            return "\(host): \(error.localizedDescription)"
        }
        switch error {
        case .unreachable:
            return "\(host) did not answer on port \(port). Check that the machine is awake, that Caracal is running, and that the address is right."
        case .serverError(let code, let message):
            return "\(host) answered with status \(code)\(message.map { ", \($0)" } ?? "")."
        case .certificateRejected:
            return "\(host) answered, but with a certificate that is not the one Serval pinned. Remove the host and add it again to pair with its new identity."
        case .incompatibleHost(let spoken, let needed):
            return "\(host) is running a different version of Caracal: it speaks protocol \(spoken.map(String.init) ?? "none") and Serval needs \(needed)."
        case .malformedResponse, .replyTooLarge, .unpaired:
            return "\(host) did not identify itself as a compatible Caracal host."
        }
    }

    /// Forgets a saved host: the record, its pairing, and the pinned
    /// certificate.
    ///
    /// A machine that is still answering goes straight back under Discoverable,
    /// ready to pair again.
    func remove(_ host: HostRecord) async {
        // The PC forgets this Mac too, so it leaves Caracal's Paired Devices
        // instead of staying there as a certificate nothing holds. Sent now,
        // while the pinned certificate the paired channel needs is still on
        // record, and not awaited: a host that is off would hold the removal
        // up for two request timeouts, and the local record goes either way.
        // A host that never hears it keeps the entry until it is removed in
        // Caracal's own window.
        if host.pairState == .paired, host.pinnedServerCertDER != nil {
            let client = client(for: host)
            let name = host.name
            Task {
                do {
                    let removed = try await client.unpairThisClient()
                    ServalLog.event(.hostUnpairedOnRemoval,
                                    removed
                                        ? "\(name) no longer lists this Mac as a paired device"
                                        : "\(name) had no paired-device entry for this Mac")
                } catch {
                    ServalLog.failure(.hostUnpairedOnRemoval,
                                      "\(name) was removed here but still lists this Mac as a paired device: \(error)")
                }
            }
        }
        let lastStatus = status(for: host)
        try? await store.remove(id: host.id)
        adopt(await store.all())
        if let row = discoverable.first(where: { $0.hostUUID != nil && $0.hostUUID == host.hostUUID }) {
            record(lastStatus, for: row.id)
            Task { await refresh(row, force: true) }
        }
    }

    /// Stores the browser icon on the saved host. Passing nil returns it to
    /// the paired PC or unpaired display-lock icon. Discoverable rows are deliberately
    /// excluded because they do not have a record on disk yet.
    func setIconSymbol(_ symbolName: String?, for host: HostRecord) async {
        guard var updated = hosts.first(where: { $0.id == host.id }) else { return }
        updated.iconSymbolName = symbolName
        try? await save(updated)
    }

    // MARK: - Wake-on-LAN

    /// Whether the Wake action can be triggered for this host right now.
    func canWake(_ host: HostRecord) -> Bool {
        let state = wakeState(for: host)
        return state.isPressable || state == .checking
    }

    /// What the header's Wake control is doing for one host.
    enum WakeState: Equatable {
        /// Host is not paired yet.
        case unpaired
        /// Host is already answering.
        case notNeeded
        /// Paired host has not reported a MAC address yet.
        case missingMAC
        /// Paired host has no address on record.
        case noAddress
        /// Still waiting for the initial status check.
        case checking
        /// Offline and ready to wake.
        case ready
        /// A packet went out and the host has not answered yet.
        case waiting
        /// ``wakeReplyDeadline`` passed with the host still silent. Pressing
        /// again sends another packet.
        case failed

        var isPressable: Bool { self == .ready || self == .failed }
    }

    /// How long a wake has to produce an answering host before the button says
    /// it did not.
    private static let wakeReplyDeadline = Duration.seconds(120)

    private struct WakeSession {
        let token = UUID()
        var failed = false
        var deadlineTask: Task<Void, Never>?
        var watchUntil: ContinuousClock.Instant
    }

    private var wakeSessions: [HostRecord.ID: WakeSession] = [:]

    func wakeState(for host: HostRecord) -> WakeState {
        guard host.pairState == .paired else { return .unpaired }
        if case .online = status(for: host) { return .notNeeded }
        guard let mac = host.mac, !mac.isEmpty else { return .missingMAC }
        guard !host.addresses.candidates.isEmpty else { return .noAddress }
        if let session = wakeSessions[host.id] {
            return session.failed ? .failed : .waiting
        }
        switch status(for: host) {
        case .unknown, .checking:
            return .checking
        case .unreachable, .networkBlocked:
            return .ready
        case .online:
            return .notNeeded
        }
    }

    /// What one wake request actually did, so a caller with no button to grey
    /// out (an intent or control URL) can say something true about it.
    enum WakeOutcome: Equatable {
        /// Packets went out; the recheck loop is watching for the host.
        case sent(packets: Int)
        /// The host is answering right now, so nothing was sent.
        case alreadyOnline
        /// Nothing can be sent: not paired, no MAC on record, or no address.
        case unavailable(reason: String)
        /// The packets could not be written to any socket.
        case sendFailed(message: String)
    }

    /// Sends a Wake-on-LAN magic packet to a sleeping host, then rechecks it so
    /// the row turns green on its own once the machine is up.
    @discardableResult
    func wake(_ host: HostRecord) async -> WakeOutcome {
        guard host.pairState == .paired else {
            return .unavailable(reason: "\(host.name) is not paired, so Serval will not wake it.")
        }
        guard let mac = host.mac, !mac.isEmpty else {
            return .unavailable(reason: """
                Serval has no MAC address on record for \(host.name); it learns one \
                the first time the host answers while awake.
                """)
        }
        guard !host.addresses.candidates.isEmpty else {
            return .unavailable(reason: "\(host.name) has no address on record to send to.")
        }
        if case .online = status(for: host) { return .alreadyOnline }

        wakeSessions[host.id]?.deadlineTask?.cancel()
        var session = WakeSession(
            failed: false,
            deadlineTask: nil,
            watchUntil: refreshClock.now.advanced(by: Self.wakeWatchDuration)
        )
        let sessionToken = session.token
        session.deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: Self.wakeReplyDeadline)
            guard !Task.isCancelled, let self else { return }
            guard var current = self.wakeSessions[host.id],
                  current.token == sessionToken,
                  !current.failed else { return }
            current.failed = true
            current.deadlineTask = nil
            self.wakeSessions[host.id] = current
            ServalLog.failure(.wakeFailed,
                              "\(host.name) had not answered \(Self.wakeReplyDeadline.components.seconds)s after its wake packets")
        }
        wakeSessions[host.id] = session

        let sent: Int
        do {
            sent = try await WakeOnLAN.wake(mac: mac,
                                            hostAddresses: host.addresses.candidates)
            ServalLog.event(.wakeSent, "sent \(sent) wake packets for \(host.name)")
        } catch {
            ServalLog.failure(.wakeFailed, "wake packet to \(host.name) failed: \(String(describing: error))")
            if var current = wakeSessions[host.id], current.token == sessionToken {
                current.failed = true
                current.deadlineTask?.cancel()
                current.deadlineTask = nil
                wakeSessions[host.id] = current
            }
            return .sendFailed(message: error.localizedDescription)
        }

        lastProbeAt[host.id] = nil
        await refresh(host, force: true)
        return .sent(packets: sent)
    }

    /// The MAC to store for a reached host. Prefers the address the host reports
    /// in serverinfo, which rides every probe, works away from home, and needs
    /// no ARP read the sandbox is denied on macOS 26+. Falls back to the kernel
    /// ARP table for whichever address answered when the host reports no MAC or
    /// an all-zero one.
    private func captureMAC(from serverInfo: ServerInfo, respondingAddress: String) async -> String? {
        if let reported = WakeOnLAN.reportedMAC(serverInfo.mac) {
            return reported
        }
        return await resolvedMAC(for: respondingAddress)
    }

    /// The ARP table's MAC for an address, read off the main actor. Only an IPv4
    /// literal has an ARP entry; a hostname or IPv6 address returns nil, and the
    /// stored MAC (if any) is left untouched.
    private func resolvedMAC(for address: String) async -> String? {
        await Task.detached { WakeOnLAN.macAddress(forIPv4: address) }.value
    }

    // MARK: - Wiring

    func address(for host: HostRecord) -> HostAddress {
        HostAddress(host: host.preferredAddress ?? host.name)
    }

    /// A client carrying whatever pairing state the host has. Every host uses
    /// TLS; paired hosts also present their identity and enforce the saved pin.
    func client(for host: HostRecord) -> NvHTTPClient {
        client(for: host, at: address(for: host).host)
    }

    /// The client this host and address already have for streaming/control, or
    /// a new one when the certificate has moved out from under the old one.
    func client(for host: HostRecord, at address: String) -> NvHTTPClient {
        cachedClient(for: host, at: address, in: &clients)
    }

    /// Dedicated polling client for `/serverinfo` probes, isolated from stream
    /// sessions.
    private func pollClient(for host: HostRecord, at address: String) -> NvHTTPClient {
        cachedClient(for: host, at: address, in: &pollClients)
    }

    private func cachedClient(for host: HostRecord, at address: String,
                              in pool: inout [ClientKey: CachedClient]) -> NvHTTPClient {
        let key = ClientKey(hostID: host.id, address: address)
        if let cached = pool[key],
           cached.pinnedServerCertDER == host.pinnedServerCertDER {
            return cached.client
        }
        let client = NvHTTPClient(address: HostAddress(host: address),
                                  credentials: host.pinnedServerCertDER == nil ? nil : identityStore,
                                  pinnedServerCertDER: host.pinnedServerCertDER)
        pruneClients(in: &pool, for: host, keeping: address)
        pool[key] = CachedClient(pinnedServerCertDER: host.pinnedServerCertDER,
                                 client: client)
        return client
    }

    /// TLS without a saved pin, used before pairing and to distinguish a
    /// replaced certificate from an offline host.
    func unpinnedClient(for host: HostRecord) -> NvHTTPClient {
        unpinnedClient(for: host, at: address(for: host).host)
    }

    /// Built fresh every time, unlike ``client(for:at:)``.
    ///
    /// This only runs once the pinned probe has failed on every address, so
    /// there is no live connection for a pooled session to keep warm, and a
    /// host that spends the evening switched off would otherwise leave a second
    /// idle session, delegate and thread behind for the rest of the run.
    func unpinnedClient(for host: HostRecord, at address: String) -> NvHTTPClient {
        NvHTTPClient(address: HostAddress(host: address),
                     credentials: nil, pinnedServerCertDER: nil)
    }

    private struct ClientKey: Hashable {
        let hostID: HostRecord.ID
        let address: String
    }

    /// A cached client and the certificate its session's delegate pins.
    ///
    /// The delegate is immutable and built from exactly that certificate, so a
    /// host that was reinstalled and now serves a different one can never be
    /// reached through this session again: the pin is compared on every lookup
    /// and a mismatch replaces the entry rather than reusing it. That is the
    /// case the unpinned fallback exists to detect, and the one a cache keyed
    /// on the address alone would break.
    private struct CachedClient {
        let pinnedServerCertDER: Data?
        let client: NvHTTPClient
    }

    private func pruneClients(in pool: inout [ClientKey: CachedClient],
                              for host: HostRecord, keeping address: String) {
        var live = Set(host.addresses.candidates)
        live.insert(address)
        pool = pool.filter { $0.key.hostID != host.id || live.contains($0.key.address) }
    }

    /// Flushes pooled polling connections for one host so the next probe opens
    /// a fresh TCP/TLS connection.
    private func dropPollConnections(for id: HostRecord.ID) async {
        let held = pollClients.filter { $0.key.hostID == id }.map(\.value.client)
        for client in held {
            await client.dropPooledConnections()
        }
    }

    /// Flushes all pooled polling connections across every host.
    private func dropAllPollConnections() async {
        let held = pollClients.values.map(\.client)
        for client in held {
            await client.dropPooledConnections()
        }
    }

    /// Lets go of every streaming and polling session held for a host.
    private func invalidateClients(for id: HostRecord.ID) {
        clients = clients.filter { $0.key.hostID != id }
        pollClients = pollClients.filter { $0.key.hostID != id }
    }

    /// Errors the user reads. Each one says what happened and what to do.
    static func describe(_ error: any Error, host: HostRecord) -> String {
        let name = host.name
        switch error {
        case let error as PairingError:
            switch error {
            case .incorrectPIN:
                return "\(name) rejected the PIN. The digits typed into Caracal did not match the ones Serval showed, so the two sides derived different keys. Starting over gives you a new PIN."
            case .invalidServerSignature:
                return "\(name) could not prove it owns the certificate it sent. Something is answering for that address that is not the host you paired with. Do not enter the PIN again until you know what it is."
            case .invalidServerCertificate:
                return "\(name) sent a certificate Serval could not read. If that machine is not running Caracal, this is the wrong address."
            case .notPaired(let step):
                return "\(name) stopped the handshake at \(step.rawValue). If a previous attempt was interrupted, wait a moment and try again."
            case .hostRejected(let step, let code, let message):
                return "\(name) refused the \(step.rawValue) step with status \(code)\(message.map { ", \($0)" } ?? "")."
            case .malformedResponse(let step, let field):
                return "\(name) sent a \(step.rawValue) reply missing \(field). That is not a response Serval knows how to read."
            case .invalidClientCertificate:
                return "Serval's own certificate could not be read. Its Keychain item may have been changed or removed."
            case .invalidBlockLength, .invalidKeyLength, .cryptoFailure:
                return "The handshake with \(name) failed inside the crypto step. This is a bug in Serval, not something you did wrong."
            }
        case let error as NvHTTPError:
            switch error {
            case .unreachable:
                return "\(name) did not answer on port \(host.port). Check that the machine is awake, that Caracal is running, and that the address is right."
            case .unpaired:
                return "\(name) does not recognize this copy of Serval. Pair with it again."
            case .malformedResponse, .replyTooLarge:
                return "\(name) sent a reply Serval could not read."
            case .incompatibleHost(let spoken, let needed):
                return "\(name) is running a different version of Caracal: it speaks protocol \(spoken.map(String.init) ?? "none") and Serval needs \(needed). Update whichever side is behind."
            case .certificateRejected:
                return "\(name) answered, but with a certificate that is not the one Serval pinned. Its identity changed; pair with it again."
            case .serverError(let code, let message):
                return "\(name) answered with status \(code)\(message.map { ", \($0)" } ?? "")."
            }
        default:
            return "\(name): \(error.localizedDescription)"
        }
    }
}


    /// Whether a failed probe says anything a reader can act on.
    ///
    /// ``HostProbe/firstResponding(candidates:preferenceGrace:probe:)`` cancels
    /// the remaining probes as soon as one wins, and a cancelled URLSession task
    /// reports `NSURLErrorCancelled`. Logging those put two lines reading "did
    /// not answer over TLS" under every successful probe of a three-address
    /// host, which is both false and the same sentence a genuinely offline host
    /// produces.
    ///
    /// `taskWasCancelled` is what separates the two, and it has to be read in
    /// the probe itself: losing the race cancels the surrounding `Task`, while a
    /// challenge this app refused cancels only the URLSession task. Both arrive
    /// as `NSURLErrorCancelled`, so the error alone cannot tell them apart, and
    /// filtering on the error is how the pin rejection went missing entirely.
    nonisolated private func isWorthReporting(_ error: any Error,
                                              taskWasCancelled: Bool) -> Bool {
        if case NvHTTPError.unreachable(let underlying) = error,
           (underlying as? URLError)?.code == .cancelled {
            return !taskWasCancelled
        }
        return true
    }

    /// Whether a failed probe got as far as something answering.
    ///
    /// A request that timed out or could not connect says the machine is not
    /// there. Everything else says something is listening on that port and
    /// turned this particular request away: a TLS handshake that failed, a
    /// certificate this client refused, a reply that did not parse, a host
    /// speaking the wrong protocol. That is the only case where asking again
    /// without the pinned certificate can learn anything, and asking a silent
    /// address twice costs a second full round of connect timeouts.
    nonisolated private func reachedAListener(_ error: any Error) -> Bool {
        guard case NvHTTPError.unreachable(let underlying) = error,
              let urlError = underlying as? URLError else { return true }
        switch urlError.code {
        case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet, .dataNotAllowed:
            return false
        default:
            // Including `.cancelled`, which is this app's own delegate refusing
            // a certificate that is not the pinned one. That host is serving.
            return true
        }
    }

    /// The part of a probe failure worth putting in a log line.
    nonisolated private func describeProbe(_ error: any Error) -> String {
        if case NvHTTPError.certificateRejected = error {
            return "its certificate is not the pinned one"
        }
        if case NvHTTPError.unreachable(let underlying) = error,
           let urlError = underlying as? URLError {
            return "\(urlError.localizedDescription) (\(urlError.code.rawValue))"
        }
        return String(describing: error)
    }

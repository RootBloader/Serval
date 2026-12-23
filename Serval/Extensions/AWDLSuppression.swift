import Foundation
import MoonlightCore
import ServiceManagement
import Synchronization
import os

/// The app's side of WiFi Fastlane: an XPC client that asks the root helper to
/// bring `awdl0` down for the life of a Wi-Fi stream and back up when it ends.
///
/// AWDL is the radio macOS shares with AirDrop, AirPlay, Sidecar and Continuity,
/// and it time-slices the Wi-Fi radio in bursts that stall video pacing and
/// starve the audio ring. Bringing it down for a Wi-Fi
/// stream removes both at once. A wired stream never touches it.
///
/// Everything here is best-effort. If the helper is not installed or not
/// enabled, or the mach service cannot be reached, the calls are silent no-ops:
/// the stream still runs, and the Extensions tab shows why AWDL was left alone.
/// `MainActor` because `StreamController` drives it from the main actor and the
/// `NSXPCConnection` is only ever touched here.
@MainActor
final class AWDLSuppression {
    static let shared = AWDLSuppression()

    private var connection: NSXPCConnection?
    /// Distinguishes callbacks from an old connection from the live one. A
    /// failed restore deliberately replaces its connection, and the old
    /// invalidation callback must not clear the replacement after it opens.
    private var connectionGeneration = 0
    /// Set as soon as a `suppress` goes out, so `restore` runs whenever there
    /// might be something to undo. A teardown that never suppressed, a wired
    /// stream or a Mac without the helper, still makes no XPC call at all.
    ///
    /// Deliberately not "the helper acknowledged it". The helper brings awdl0
    /// down whether or not this side ever hears the reply, so a suppress that
    /// timed out on the way back recorded nothing and left the interface down
    /// with no restore coming. A restore with nothing to undo costs one
    /// `ifconfig awdl0 up` on an interface that is already up, which is what
    /// the helper itself runs when a connection drops.
    private var isSuppressed = false
    /// Whether the last suppress was actually acknowledged.
    ///
    /// ``isSuppressed`` alone cannot gate the next stream's suppress. It is set
    /// before the call goes out and cleared only by a confirmed restore, so one
    /// helper that stops answering pins it `true` for the rest of the launch
    /// and every later `suppress()` returns at the guard without making a call.
    /// Measured: after the first `FAST-005`, four consecutive Wi-Fi streams
    /// logged no FAST line at all while `awdl0` stayed up, and the Extensions
    /// tab still read "On". Tracking the acknowledgement separately keeps the
    /// ownership bit doing its job for restore while letting a stream that may
    /// not be suppressed try again and say so.
    private var isSuppressConfirmed = false
    /// The suppress currently on the wire, if any.
    ///
    /// `restore` waits on this before reading ``isSuppressed``. Both calls are
    /// main-actor, but both suspend, so a stream that ended while its suppress
    /// was still in flight had teardown's restore read `false`, do nothing and
    /// return, and the suppress then completed behind it. That leaves awdl0
    /// down with no owner: AirDrop, AirPlay, Sidecar and Handoff stay broken
    /// until Serval is restarted.
    private var inFlightSuppress: Task<Void, Never>?
    /// Coalesces overlapping teardown paths onto one restore sequence. A core
    /// termination event can arrive while an explicit stop is already waiting
    /// for the same core, and both paths are allowed to call `restore()`.
    private var inFlightRestore: Task<Bool, Never>?

    /// How long a helper call may go unanswered before it is given up on.
    ///
    /// The helper's whole job is one `ifconfig` run, which answers in
    /// milliseconds, so past this it is not being slow. It is
    /// `Process.waitUntilExit()` blocked inside the helper's XPC handler with
    /// nothing left to resume the continuation: no reply and no connection
    /// error. `restore` is awaited from `applicationShouldTerminate`, so
    /// without a deadline that state hangs Command-Q for good.
    private static let replyDeadline = Duration.seconds(2)


    private init() {}

    /// Whether the Fastlane daemon is registered and enabled right now. The
    /// Extensions tab reads the fuller `SMAppService.Status`; this is the yes/no
    /// the stream path needs.
    static var isEnabled: Bool {
        SMAppService.daemon(plistName: WiFiFastlane.daemonPlistName).status == .enabled
    }

    /// Brings `awdl0` down, if the helper is enabled and it is not already down.
    /// A no-op otherwise.
    func suppress() async {
        // An unconfirmed suppress is not a suppress. Retrying costs one
        // `ifconfig awdl0 down` on an interface that may already be down.
        guard !isSuppressed || !isSuppressConfirmed, inFlightSuppress == nil else { return }
        guard Self.isEnabled else { return }
        isSuppressed = true
        // Run through a stored task rather than awaiting the call directly:
        // that handle is the only thing a concurrent `restore` can wait on.
        let task = Task { @MainActor in
            let down = await self.call { proxy, reply in proxy.suppress(reply: reply) }
            self.isSuppressConfirmed = down
            if down {
                ServalLog.event(.fastlaneAWDLDown, "brought awdl0 down for the Wi-Fi stream")
            } else {
                ServalLog.failure(.fastlaneAWDLDownFailed, "WiFi Fastlane helper did not bring awdl0 down; leaving the radio shared")
            }
        }
        inFlightSuppress = task
        await task.value
        if inFlightSuppress == task { inFlightSuppress = nil }
    }

    /// Brings `awdl0` back up if this controller might have taken it down.
    /// Runs on every stream teardown; when nothing was suppressed it returns
    /// without touching XPC, so a wired stream and a Mac without the helper add
    /// no teardown cost.
    ///
    /// A failed first call gets one fresh connection and one retry. Invalidating
    /// the old connection is part of the recovery: the helper's server-side
    /// invalidation handler also runs `ifconfig awdl0 up`. No polling or
    /// unbounded retry remains after those two attempts. The ownership bit is
    /// cleared only after a confirmed reply, so another teardown can try again.
    @discardableResult
    func restore() async -> Bool {
        // The suppress this has to undo may still be on the wire. Waiting for
        // it makes the pair strictly ordered instead of a race, whichever way
        // a teardown overlaps a stream that had only just started.
        await inFlightSuppress?.value
        if let inFlightRestore { return await inFlightRestore.value }
        guard isSuppressed else { return true }

        let task = Task { @MainActor [self] in
            var restored = await call { proxy, reply in proxy.restore(reply: reply) }
            if !restored {
                // This asks the old helper connection to perform its own
                // disconnect cleanup, then gives a relaunched or recovered
                // helper one bounded chance to confirm the interface is up.
                invalidateConnection()
                await Task.yield()
                restored = await call { proxy, reply in proxy.restore(reply: reply) }
            }

            if restored {
                isSuppressed = false
                isSuppressConfirmed = false
                ServalLog.event(.fastlaneAWDLRestored,
                                "brought awdl0 back up after the stream")
            } else {
                // Trigger the second connection's server-side cleanup too. Keep
                // `isSuppressed` set so any later teardown will retry rather
                // than assuming an unconfirmed restore succeeded.
                invalidateConnection()
                // That invalidation asks the helper's disconnect handler to run
                // `ifconfig awdl0 up`, so the interface may well be up now. The
                // suppress is no longer something this side can vouch for, and
                // the next stream has to make the call again rather than skip it.
                isSuppressConfirmed = false
                ServalLog.failure(
                    .fastlaneAWDLRestoreUnconfirmed,
                    "WiFi FastLane could not confirm awdl0 restore after a fresh-connection retry")
            }
            return restored
        }
        inFlightRestore = task
        let restored = await task.value
        if inFlightRestore == task { inFlightRestore = nil }
        return restored
    }

    /// Whether the helper answers right now.
    ///
    /// `SMAppService.Status` cannot answer this. It reports that a registration
    /// exists and was approved, which is a different question from whether
    /// launchd will spawn the binary behind it. A daemon whose code signature
    /// launchd rejects sits at `last exit code = 78: EX_CONFIG` and still reads
    /// `.enabled`, which is how the Extensions tab came to show "On" for a
    /// helper that had failed to spawn 257 times.
    ///
    /// So the tab asks the helper instead of asking the registry about it.
    /// `ping` reaches the same mach service a suppress reaches, over the same
    /// connection, under the same deadline, so an answer here means a stream's
    /// suppress would land too. Quiet on purpose: the caller logs the state
    /// change, not the poll.
    func probe() async -> Bool {
        guard Self.isEnabled else { return false }
        return await call(quiet: true) { proxy, reply in proxy.ping(reply: reply) }
    }

    /// Whether `awdl0` is up right now, read straight off the interface list.
    ///
    /// Unprivileged, and independent of the helper, which is the entire point.
    /// Every other signal in this file is an XPC reply, and there is no XPC
    /// reply to be had from a helper launchd will not spawn.
    /// `WakeOnLAN.localBroadcastAddresses` reads the same list from inside the
    /// same sandbox, so this needs no entitlement of its own.
    ///
    /// `nil` means awdl0 was not in the list, which is not the same as "down".
    /// An interface with no addresses left can drop out of `getifaddrs`
    /// entirely, so absent is inconclusive and callers must treat it as such
    /// rather than as good news.
    static func isAWDLUp() -> Bool? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard String(cString: current.pointee.ifa_name) == "awdl0" else { continue }
            return Int32(current.pointee.ifa_flags) & IFF_UP != 0
        }
        return nil
    }

    // MARK: - XPC

    /// Makes one call and resolves to whether the helper replied success.
    ///
    /// The reply, the connection's error handler, or the deadline settles the
    /// result, whichever fires first, guarded so the continuation resumes
    /// exactly once. A dead service, a missing one, and a helper that is alive
    /// but never answers all resolve to `false` rather than hanging the caller.
    /// `quiet` suppresses the two per-call failure codes. The Extensions tab
    /// probes on every appear and every app activation, and a broken helper
    /// would otherwise write a `FAST-005` each time and bury the stream's own
    /// lines. ``probe()`` is the only quiet caller, and it reports the state
    /// once per transition instead.
    private func call(
        quiet: Bool = false,
        _ body: (WiFiFastlaneProtocol, @escaping @Sendable (Bool) -> Void) -> Void
    ) async -> Bool {
        guard let connection = activeConnection() else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let settled = Mutex(false)
            let deadline = Mutex<Task<Void, Never>?>(nil)
            @Sendable func settle(_ value: Bool) -> Bool {
                let already = settled.withLock { done -> Bool in
                    defer { done = true }
                    return done
                }
                guard !already else { return false }
                deadline.withLock { $0?.cancel(); $0 = nil }
                continuation.resume(returning: value)
                return true
            }
            // Armed before anything is on the wire. A helper whose `ifconfig`
            // never exits sends neither a reply nor a connection error, and
            // there is nothing else left to resume this continuation.
            let timeout = Task {
                do {
                    try await Task.sleep(for: Self.replyDeadline)
                } catch {
                    // A reply cancels this task. Cancellation means the call
                    // answered, not that it timed out.
                    return
                }
                guard settle(false), !quiet else { return }
                ServalLog.failure(.fastlaneHelperTimeout,
                                  "WiFi FastLane helper did not answer in time")
            }
            deadline.withLock { $0 = timeout }
            // The error handler settles false, so a connection that fails to
            // reach the helper, before or after the call is on the wire, still
            // unblocks the await instead of hanging it.
            //
            // `@Sendable` keeps the literal off the main actor. NSXPC invokes
            // this block on the connection's queue, and the SDK leaves the
            // parameter unaudited for sendability, so a plain closure here
            // inherits this class's main-actor isolation and Swift 6 compiles
            // in an executor assert that kills the process on the XPC queue
            // the moment a send fails. Everything inside is safe off-main:
            // `settle` is Mutex-guarded and a continuation may resume from
            // any thread.
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                guard settle(false), !quiet else { return }
                ServalLog.failure(.fastlaneHelperXPCFailed,
                                  "WiFi FastLane XPC error: \(String(describing: error))")
            }
            guard let fastlane = proxy as? WiFiFastlaneProtocol else {
                _ = settle(false)
                return
            }
            body(fastlane) { _ = settle($0) }
        }
    }

    /// The live connection, made on first use. Cleared when it invalidates so
    /// the next call builds a fresh one rather than talking to a dead port.
    private func activeConnection() -> NSXPCConnection? {
        if let connection { return connection }
        connectionGeneration &+= 1
        let generation = connectionGeneration
        let connection = NSXPCConnection(machServiceName: WiFiFastlane.machServiceName,
                                         options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: WiFiFastlaneProtocol.self)
        // NSXPC fires both handlers on the connection's queue. `@Sendable`
        // writes that down, so the compiler holds the bodies to it instead of
        // trusting the `Task` hop by convention.
        connection.invalidationHandler = { @Sendable [weak self] in
            Task { @MainActor in self?.clearConnection(generation: generation) }
        }
        connection.interruptionHandler = { @Sendable [weak self] in
            Task { @MainActor in self?.clearConnection(generation: generation) }
        }
        connection.resume()
        self.connection = connection
        return connection
    }

    /// Drops the current channel. The helper sees the other end invalidate and
    /// performs its own unconditional restore before a retry opens a new one.
    private func invalidateConnection() {
        guard let connection else { return }
        self.connection = nil
        connection.invalidate()
    }

    private func clearConnection(generation: Int) {
        guard connectionGeneration == generation else { return }
        connection = nil
    }
}

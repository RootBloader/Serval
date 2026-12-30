import Darwin
import Dispatch
import Foundation
import os

// WiFi Fastlane's privileged helper: a root launchd daemon that brings the
// AWDL interface (awdl0) down while a Wi-Fi stream runs and back up when it
// ends. AWDL is the radio macOS shares with AirDrop, AirPlay, Sidecar and
// Continuity, and its time-slicing is what stutters video and crackles audio
// over Wi-Fi. A sandboxed app cannot call ifconfig, so the
// one privileged operation lives here and nowhere else.
//
// This is Serval's first privileged component. It does exactly two things, both
// spelled out: `/sbin/ifconfig awdl0 down` and `/sbin/ifconfig awdl0 up`. It
// takes no arguments from the client beyond which of the two to run, opens no
// files, and holds no state. It is installed and approved through SMAppService;
// the app talks to it over the mach service named in WiFiFastlaneProtocol.swift.
//
// It runs sandboxed, which is not a nicety: SMAppService refuses to register a
// daemon that is less sandboxed than the app registering it, and Serval is
// sandboxed. See WiFiFastlaneHelper.entitlements for what that costs and what
// it does not cost.

private let log = Logger(subsystem: "com.rootbloader.serval", category: "fastlane-helper")

/// The one operation the helper performs, shared by both XPC methods.
private func setAWDL(up: Bool) -> Bool {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
    task.arguments = ["awdl0", up ? "up" : "down"]
    do {
        try task.run()
        task.waitUntilExit()
        let ok = task.terminationStatus == 0
        log.notice("ifconfig awdl0 \(up ? "up" : "down", privacy: .public) exited \(task.terminationStatus)")
        return ok
    } catch {
        log.error("could not run ifconfig: \(String(describing: error), privacy: .public)")
        return false
    }
}

/// SMAppService normally stops a disabled or removed daemon with SIGTERM. One
/// dispatch source gives that graceful exit the same cleanup as an XPC client
/// disconnect. It is a one-shot process-lifetime handler, not a timer or an
/// interface watcher. SIGKILL cannot run cleanup code; a later helper launch
/// performs the unconditional startup restore below.
private let terminationSignal: DispatchSourceSignal = {
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    source.setEventHandler {
        _ = setAWDL(up: true)
        exit(EXIT_SUCCESS)
    }
    source.resume()
    return source
}()

/// Exits the helper once no copy of Serval is connected.
///
/// Serval holds a connection for as long as it runs, so the helper goes shortly
/// after Serval does. launchd starts it again for the next connection, from the
/// app that's installed by then. A helper that stayed ran the code of a replaced
/// or deleted Serval until the Mac restarted.
private final class ClientCount: @unchecked Sendable {
    /// Every property is touched on this queue, and the exit runs on it too, so
    /// a connection either cancels the exit or arrives after it.
    private let queue = DispatchQueue(label: "com.rootbloader.serval.WiFiFastlane.clients")
    private var connected = 0
    private var pendingExit: DispatchWorkItem?
    /// launchd holds a job back if it exits within 10 seconds of starting, and
    /// a stream's request would time out waiting for it.
    private let earliestExit = DispatchTime.now() + 11

    func opened() {
        queue.sync {
            connected += 1
            pendingExit?.cancel()
            pendingExit = nil
        }
    }

    func closed() {
        queue.sync {
            connected -= 1
            exitIfUnused()
        }
    }

    /// At startup, for a launch that no client follows. Registering the helper
    /// causes one.
    func started() {
        queue.sync { exitIfUnused() }
    }

    private func exitIfUnused() {
        guard connected == 0 else { return }
        pendingExit?.cancel()
        let work = DispatchWorkItem {
            log.notice("no Serval is connected; exiting")
            exit(EXIT_SUCCESS)
        }
        pendingExit = work
        // A second's grace: Serval replaces a connection that failed.
        queue.asyncAfter(deadline: max(earliestExit, .now() + 1), execute: work)
    }
}

private let clients = ClientCount()

/// The object vended to each connection. It runs as root because launchd starts
/// the daemon as root; that is the whole reason it exists.
final class FastlaneService: NSObject, WiFiFastlaneProtocol {
    func suppress(reply: @escaping @Sendable (Bool) -> Void) {
        reply(setAWDL(up: false))
    }

    func restore(reply: @escaping @Sendable (Bool) -> Void) {
        reply(setAWDL(up: true))
    }

    /// Answers without running anything. Reaching this at all is the whole
    /// result: the daemon spawned, launchd accepted its code signature, and the
    /// mach service is live. A helper that launchd will not spawn never gets
    /// here, and the client's deadline is what reports that.
    func ping(reply: @escaping @Sendable (Bool) -> Void) {
        reply(true)
    }
}

/// Accepts connections and hands each one a `FastlaneService`.
final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: WiFiFastlaneProtocol.self)
        let service = FastlaneService()
        newConnection.exportedObject = service
        // If the app goes away while awdl0 is still down (a crash, a force-quit,
        // anything that skips the app's own restore), bring it back up so a dead
        // client cannot leave AirDrop and Continuity broken until the next
        // stream. Restoring an already-up interface is harmless.
        newConnection.invalidationHandler = {
            _ = setAWDL(up: true)
            clients.closed()
        }
        clients.opened()
        newConnection.resume()
        return true
    }
}

let delegate = ListenerDelegate()
// Recover an interface left down by an earlier helper crash before accepting
// any new request. A suppress request follows immediately on an ordinary
// demand launch, so this only adds one harmless `up` before that `down`.
_ = terminationSignal
_ = setAWDL(up: true)
let listener = NSXPCListener(machServiceName: WiFiFastlane.machServiceName)
listener.delegate = delegate
listener.resume()
clients.started()
log.notice("WiFi Fastlane helper listening on \(WiFiFastlane.machServiceName, privacy: .public)")
RunLoop.main.run()

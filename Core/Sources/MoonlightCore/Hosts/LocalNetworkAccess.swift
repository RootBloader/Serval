import Foundation
import Network
import Synchronization

/// Whether macOS is letting this app talk to the LAN at all.
///
/// ### Why this exists
///
/// Every host in Serval is on the local network, so a denied Local Network
/// grant makes every host look offline. The message that came out of that said
/// the PC "did not answer, check that the machine is awake and that Sunshine is
/// running", which sends somebody to look at a PC that is running fine. The
/// real fix is one switch in System Settings, and Serval can tell the
/// difference rather than guessing from a connection error.
///
/// macOS ties the grant to the exact copy of the app it asked about: the entry
/// in System Settings carries the bundle's filename, so every new build starts
/// without it. That makes this the normal state after an update, not an edge
/// case.
///
/// ### Why it probes a host rather than asking the system
///
/// A plain `NWPathMonitor` watches the default path, and the default path is
/// satisfied: the internet works, it is only the LAN that is refused. The
/// denial shows up on a connection actually aimed at a local address, which
/// reports `waiting` with an unsatisfied path whose reason is
/// `localNetworkDenied`. So this opens one, reads the reason, and cancels it.
///
/// Nothing here polls. It runs once, after a host has already failed to answer,
/// and an idle Serval runs no monitor and schedules no timer.
public enum LocalNetworkAccess: Sendable {
    /// The grant is in place, or the failure was something else.
    case allowed
    /// macOS is refusing this app the local network. Nothing the app does will
    /// change it.
    case denied

    /// Probes one address and says whether a Local Network denial is what
    /// stopped it.
    ///
    /// Returns `.allowed` on anything that is not an outright denial, including
    /// a timeout. A slow or missing answer is not evidence of a denial, and
    /// claiming one would send somebody to a settings pane that was never the
    /// problem.
    public static func check(address: String, port: UInt16,
                             timeout: Duration = .milliseconds(700)) async -> LocalNetworkAccess {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return .allowed }

        let connection = NWConnection(host: NWEndpoint.Host(address),
                                      port: endpointPort,
                                      using: .tcp)
        let state = Mutex<(
            done: Bool,
            continuation: CheckedContinuation<LocalNetworkAccess, Never>?,
            timeoutTask: Task<Void, Never>?
        )>((false, nil, nil))

        // Resumes exactly once, whichever arrives first (connection state,
        // timeout, or task cancellation).
        @Sendable func settle(_ result: LocalNetworkAccess) {
            let (continuation, timeoutTask) = state.withLock { s -> (
                CheckedContinuation<LocalNetworkAccess, Never>?,
                Task<Void, Never>?
            ) in
                guard !s.done else { return (nil, nil) }
                s.done = true
                let continuation = s.continuation
                s.continuation = nil
                let timeoutTask = s.timeoutTask
                s.timeoutTask = nil
                return (continuation, timeoutTask)
            }
            connection.cancel()
            timeoutTask?.cancel()
            continuation?.resume(returning: result)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyDone = state.withLock { s -> Bool in
                    if s.done { return true }
                    s.continuation = continuation
                    return false
                }
                if alreadyDone || Task.isCancelled {
                    settle(.allowed)
                    if alreadyDone {
                        continuation.resume(returning: .allowed)
                    }
                    return
                }

                connection.stateUpdateHandler = { connState in
                    switch connState {
                    case .waiting, .failed:
                        // Both carry the path, and which one arrives is not
                        // something to rely on: a URLSession request refused this
                        // way fails outright with -1009 rather than waiting, and
                        // reading only `waiting` reported "allowed" for a denial
                        // that was plainly in the error it came from.
                        settle(reading(connection.currentPath))
                    case .ready, .cancelled:
                        settle(.allowed)
                    default:
                        break
                    }
                }
                connection.start(queue: DispatchQueue(label: "serval.local-network"))

                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    settle(.allowed)
                }
                let settledEarly = state.withLock { s -> Bool in
                    if s.done { return true }
                    s.timeoutTask = timer
                    return false
                }
                if settledEarly {
                    timer.cancel()
                }
            }
        } onCancel: {
            settle(.allowed)
        }
    }

    static func reading(_ path: NWPath?) -> LocalNetworkAccess {
        guard let path, path.status == .unsatisfied else { return .allowed }
        return path.unsatisfiedReason == .localNetworkDenied ? .denied : .allowed
    }

    /// The System Settings pane holding the switch, so an error can offer a
    /// button rather than directions.
    public static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")
}

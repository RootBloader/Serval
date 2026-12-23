import Foundation
import Network
import Synchronization

/// One reading of how this Mac routes traffic, taken as a stream starts.
///
/// The case worth a toast: the machine has a live ethernet link, and the
/// stream is going out over Wi-Fi anyway, because the Wi-Fi service sits
/// higher in macOS's service order or the wired interface joined after the
/// route was chosen. Nothing here watches the network afterwards; each
/// question is one `NWPathMonitor`, one path report, and a cancel, in the
/// same run-once shape as `LocalNetworkAccess`. An idle Serval runs no
/// monitor and schedules no timer.
// nonisolated: the app target defaults to MainActor, and these helpers run on
// the path monitor's queue, not the UI's.
nonisolated enum StreamRouteCheck {
    /// What one default-path report says about the stream about to run.
    struct Route: Sendable {
        /// Traffic leaves this Mac over Wi-Fi right now, wired link present or
        /// not. WiFi Fastlane keys off this: a Wi-Fi stream shares the radio
        /// with AirDrop and Continuity and is worth suppressing AWDL for, and a
        /// wired stream leaves AWDL alone.
        var isOnWifi = false
        /// Over Wi-Fi and nothing wired is carrying it. The half of the
        /// ethernet-beside-Wi-Fi question the default path can answer on its
        /// own; ``isWiredAvailable()`` answers the other half.
        var isOnWifiOnly = false
    }

    /// One default-path report, read for both things a stream start asks about
    /// the route: whether AWDL is worth suppressing, and whether Wi-Fi is
    /// carrying the stream with no wired interface in the path.
    ///
    /// One reading rather than two. Both questions are functions of the same
    /// `NWPath`, and asking them separately built a second monitor, a second
    /// queue and a second deadline for an answer the first monitor already had.
    static func currentRoute() async -> Route {
        await firstPath(of: NWPathMonitor(), timedOut: Route()) { path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            return Route(isOnWifi: wifi,
                         isOnWifiOnly: wifi && !path.usesInterfaceType(.wiredEthernet))
        }
    }

    /// Whether a wired route exists at all, which the default path cannot say:
    /// it only describes what carries traffic right now. Both reads must answer
    /// for the toast to be honest; Wi-Fi with no cable plugged in is just how
    /// the machine is set up, and nothing to announce.
    static func isWiredAvailable() async -> Bool {
        await firstPath(of: NWPathMonitor(requiredInterfaceType: .wiredEthernet),
                        timedOut: false) { $0.status == .satisfied }
    }

    /// Starts the monitor, reads its first path report, and tears it
    /// down. The handler can fire more than once and a continuation resumes
    /// exactly once, so the first answer wins and the rest are ignored; a
    /// timeout answers `timedOut` in the unexpected case where no report comes.
    private static func firstPath<Answer: Sendable>(
        of monitor: NWPathMonitor,
        timedOut: Answer,
        read: @escaping @Sendable (NWPath) -> Answer
    ) async -> Answer {
        let answered = Mutex(false)
        let deadline = Mutex<Task<Void, Never>?>(nil)

        @Sendable func settle(_ continuation: CheckedContinuation<Answer, Never>,
                              _ result: Answer) {
            let alreadyAnswered = answered.withLock { done -> Bool in
                defer { done = true }
                return done
            }
            guard !alreadyAnswered else { return }
            monitor.cancel()
            // The path almost always reports within milliseconds, and the
            // deadline used to sleep out its full two seconds afterwards
            // anyway, once per check, for an answer that had already been
            // returned.
            deadline.withLock { $0?.cancel(); $0 = nil }
            continuation.resume(returning: result)
        }

        return await withCheckedContinuation { continuation in
            // Armed before the monitor starts, so the first path report can
            // never settle ahead of the task it has to cancel.
            let timeout = Task {
                try? await Task.sleep(for: .seconds(2))
                settle(continuation, timedOut)
            }
            deadline.withLock { $0 = timeout }
            monitor.pathUpdateHandler = { path in
                settle(continuation, read(path))
            }
            monitor.start(queue: DispatchQueue(label: "com.rootbloader.serval.route-check"))
        }
    }
}

import CoreGraphics
import Dispatch

/// Decides from window-list samples when the Dock has ignored a request to hide.
struct DockHideState {
    enum Action: Equatable {
        /// The Dock is off screen, or it has ignored every request it gets.
        case idle
        /// The Dock is on screen, but Mission Control is open or this is the
        /// first sample to show it. Look again soon.
        case recheck
        /// The Dock is on screen with nothing to explain it.
        case requestHide
    }

    /// Requests per appearance. A Dock that ignores this many is left alone
    /// until it goes away or Mission Control opens.
    static let maximumRequests = 3

    private var requests = 0
    private var wasUnexplained = false

    mutating func observe(exposeIsShowing: Bool, dockIsOnScreen: Bool) -> Action {
        guard dockIsOnScreen, !exposeIsShowing else {
            requests = 0
            wasUnexplained = false
            return dockIsOnScreen ? .recheck : .idle
        }
        // An ordinary return to the app has the Dock on screen for a moment
        // while it hides, so one sample proves nothing.
        guard wasUnexplained else {
            wasUnexplained = true
            return .recheck
        }
        guard requests < Self.maximumRequests else { return .idle }
        requests += 1
        return .requestHide
    }
}

/// Finds a Dock that stayed on screen after the active app asked to hide it.
///
/// Choosing a window in Mission Control activates its app while Mission Control
/// is still open. AppKit puts the app's presentation options back at that
/// moment, but the Dock can miss it. Measured on macOS 27: Mission Control
/// closed, `currentSystemPresentationOptions` read hide-Dock and hide-menu-bar,
/// and the Dock was still drawn 1.5 s later. No notification reports this, so
/// the watch reads the window list, where a hidden Dock has no window at layer
/// 20. Owner names and layers need no Screen Recording permission.
///
/// A query takes about 2 ms, off the main thread. It runs once a second while
/// the Dock is hidden and ten times a second while the Dock is on screen.
@MainActor
public final class DockHideWatch {
    private nonisolated static let idleInterval: DispatchTimeInterval = .seconds(1)
    private nonisolated static let recheckInterval: DispatchTimeInterval = .milliseconds(100)
    private nonisolated static let dockOwner = "Dock"
    private nonisolated static let dockLayer = 20

    private let queue = DispatchQueue(label: "com.rootbloader.serval.dock-watch",
                                      qos: .utility)
    /// Changes on every start and stop, so a sample already on its way to the
    /// main actor can't act for a watch that has ended.
    private var generation: UInt = 0
    private var isRunning = false
    private var state = DockHideState()
    private var onStuck: (@MainActor () -> Void)?

    public init() {}

    /// Starts watching, first sample now. Does nothing if already running.
    public func start(onStuck: @escaping @MainActor () -> Void) {
        guard !isRunning else { return }
        isRunning = true
        generation &+= 1
        state = DockHideState()
        self.onStuck = onStuck
        sample(after: .nanoseconds(0), generation: generation)
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        generation &+= 1
        onStuck = nil
    }

    private func sample(after delay: DispatchTimeInterval, generation: UInt) {
        queue.asyncAfter(deadline: .now() + delay) { @Sendable [weak self] in
            let surfaces = Self.surfacesOnScreen()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.observe(surfaces, generation: generation)
                }
            }
        }
    }

    private func observe(_ surfaces: (expose: Bool, dock: Bool), generation: UInt) {
        guard isRunning, generation == self.generation else { return }
        let action = state.observe(exposeIsShowing: surfaces.expose,
                                   dockIsOnScreen: surfaces.dock)
        if action == .requestHide { onStuck?() }
        // `onStuck` may have stopped or restarted the watch.
        guard isRunning, generation == self.generation else { return }
        sample(after: action == .idle ? Self.idleInterval : Self.recheckInterval,
               generation: generation)
    }

    private nonisolated static func surfacesOnScreen() -> (expose: Bool, dock: Bool) {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly],
                                                       kCGNullWindowID) as? [[String: Any]] else {
            return (false, false)
        }
        return (windows.contains(where: MissionControlWatch.isShield),
                windows.contains { window in
                    window[kCGWindowOwnerName as String] as? String == dockOwner
                        && window[kCGWindowLayer as String] as? Int == dockLayer
                })
    }
}

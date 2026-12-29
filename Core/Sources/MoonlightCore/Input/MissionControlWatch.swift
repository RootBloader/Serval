import AppKit
import CoreGraphics
import Synchronization

/// Watches for Mission Control and App Exposé, which macOS announces to nobody.
///
/// Every other way out of capture has a notification behind it: the app stops
/// being active, the window stops being key. Mission Control has neither.
/// Measured on macOS 27: with Mission Control open, the app stayed
/// `NSApp.isActive`, its window stayed key, `frontmostApplication` did not
/// move, and not one of `didResignActive`, `didResignKey`, `didResignMain`,
/// `didChangeOcclusionState` or `activeSpaceDidChange` fired. So a captured
/// stream stayed captured: the pointer was still detached from the mouse, and
/// Mission Control is nothing but a thing to point at.
///
/// What does change is the window list. The window server puts a shield window
/// up over everything while Exposé is on screen, owned by `WindowManager` at
/// layer 19, and takes it away again on the way out:
///
/// ```
/// closed:  Window Server layer=24, Dock layer=20, three app windows at layer 0
/// open:    ... plus WindowManager layer=19, layer=14, layer=2, layer=0
/// ```
///
/// So this polls for that window. Owner name and layer only, both of which
/// `CGWindowListCopyWindowInfo` reports without Screen Recording permission;
/// window *names* need it, so none are read here.
///
/// Polling is the disagreeable part and it is the only part that works. It runs
/// on a background queue at 10 Hz, and only while a stream holds capture, so an
/// idle Serval polls nothing and the stream's main thread is never asked to
/// wait on the window server.
protocol ExposeWatching: AnyObject {
    /// Called on the main actor when Exposé appears and again when it goes.
    /// Starting the watch twice is a no-op, as is stopping one that is not
    /// running.
    func start(onChange: @escaping @MainActor (Bool) -> Void)
    func stop()
}

/// Turns window-list samples into Exposé state changes. Its initial state is
/// deliberately "not showing": if capture begins after the shield is already
/// on screen, the first positive sample must still release the pointer.
struct ExposeVisibilityState {
    private var isShowing = false

    mutating func observe(_ showing: Bool) -> Bool? {
        guard showing != isShowing else { return nil }
        isShowing = showing
        return showing
    }
}

final class MissionControlWatch: ExposeWatching, @unchecked Sendable {
    /// The shield window's owner and layer, which is the whole signature. Both
    /// are stable across Mission Control, App Exposé, and Show Desktop, and all
    /// three want the pointer back for the same reason.
    private static let shieldOwner = "WindowManager"
    private static let shieldLayer = 19

    /// Ten times a second. The window-list query stays off the main thread, and
    /// a captured pointer is returned early in Mission Control's animation.
    private static let interval: DispatchTimeInterval = .milliseconds(100)

    private let queue = DispatchQueue(label: "com.rootbloader.serval.expose-watch",
                                      qos: .userInteractive)
    private struct Lifecycle {
        var generation: UInt = 0
        var isRequested = false
    }
    /// `stop()` invalidates an already-enqueued main-actor callback before the
    /// queue gets around to cancelling its timer. Without this, an old Exposé
    /// entry could poison the next capture after focus had already changed.
    private let lifecycle = Mutex(Lifecycle())
    /// Touched on ``queue`` only.
    private var timer: DispatchSourceTimer?
    private var visibility = ExposeVisibilityState()

    func start(onChange: @escaping @MainActor (Bool) -> Void) {
        let generation: UInt? = lifecycle.withLock { lifecycle in
            guard !lifecycle.isRequested else { return nil }
            lifecycle.generation &+= 1
            lifecycle.isRequested = true
            return lifecycle.generation
        }
        guard let generation else { return }

        queue.async { [self] in
            guard isCurrent(generation), timer == nil else { return }
            visibility = ExposeVisibilityState()
            sample(generation: generation, onChange: onChange)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval)
            timer.setEventHandler { [self] in
                sample(generation: generation, onChange: onChange)
            }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        let wasRequested = lifecycle.withLock { lifecycle in
            guard lifecycle.isRequested else { return false }
            lifecycle.isRequested = false
            lifecycle.generation &+= 1
            return true
        }
        guard wasRequested else { return }

        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    private func isCurrent(_ generation: UInt) -> Bool {
        lifecycle.withLock {
            $0.isRequested && $0.generation == generation
        }
    }

    /// Runs on the private queue. The second generation check is on the main
    /// actor so a `stop()` that races an enqueued callback wins before it can
    /// change capture state.
    private func sample(
        generation: UInt,
        onChange: @escaping @MainActor (Bool) -> Void
    ) {
        guard isCurrent(generation) else { return }
        let showing = Self.isExposeOnScreen()
        guard let change = visibility.observe(showing) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            MainActor.assumeIsolated { onChange(change) }
        }
    }

    static func isExposeOnScreen() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly],
                                                       kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return windows.contains(where: isShield)
    }

    static func isShield(_ window: [String: Any]) -> Bool {
        window[kCGWindowOwnerName as String] as? String == shieldOwner
            && window[kCGWindowLayer as String] as? Int == shieldLayer
    }
}

/// The watch the tests get: nothing polls, and no window server is asked
/// anything from a test process.
final class NoopExposeWatch: ExposeWatching {
    func start(onChange: @escaping @MainActor (Bool) -> Void) {}
    func stop() {}
}

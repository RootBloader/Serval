import Foundation
import GameController
import Synchronization

/// What ``GCMouseSource`` knows about itself, for diagnostics or a test to read.
public struct GCMouseStatistics: Sendable, Hashable {
    /// Deltas the GameController handler delivered while the source was running.
    public var deltasReceived: Int

    /// Deltas that arrived after ``GCMouseSource/stop()`` cleared the handlers.
    ///
    /// An assertion rather than a measurement: it should stay zero. A nonzero
    /// value means a handler outlived the stop that was supposed to remove it,
    /// and a mouse handler that keeps firing after capture is released feeds
    /// motion into a stream nobody is pointing at.
    public var deltasWhileStopped: Int

    /// Mice with a handler installed right now.
    public var attachedDevices: Int

    public init(deltasReceived: Int = 0,
                deltasWhileStopped: Int = 0,
                attachedDevices: Int = 0) {
        self.deltasReceived = deltasReceived
        self.deltasWhileStopped = deltasWhileStopped
        self.attachedDevices = attachedDevices
    }
}

/// When GameController last delivered, read without a lock by whoever has to
/// compare it against another source's events.
///
/// The times are seconds since boot on the clock `NSEvent.timestamp` uses, so
/// "did GameController deliver after this AppKit event happened" is one
/// comparison. They're stamped when the handler runs, on its own queue, which
/// doesn't wait for the main thread.
public struct GCMouseActivity: Sendable, Equatable {
    /// Deltas delivered while the source was running.
    public var deltas: Int
    /// When the newest delta arrived. Zero before the first.
    public var lastDeltaAt: TimeInterval
    /// When the first delta of the unbroken run the newest one belongs to
    /// arrived. A pause longer than ``pause`` starts a new run.
    public var runStartedAt: TimeInterval

    /// The same 100 ms ``MotionSourceTiming`` reads as the hand coming off
    /// the mouse.
    public static let pause: TimeInterval = 0.1

    public init(deltas: Int = 0,
                lastDeltaAt: TimeInterval = 0,
                runStartedAt: TimeInterval = 0) {
        self.deltas = deltas
        self.lastDeltaAt = lastDeltaAt
        self.runStartedAt = runStartedAt
    }
}

/// Reads unaccelerated mouse deltas from the GameController framework, the mouse
/// sibling of ``GameControllerSource``.
///
/// The app is sandboxed. `CGEventTap` and `IOHIDManager` are the usual ways to
/// get raw pointer motion and neither is available under App Sandbox, so
/// `GCMouseInput` is what is left. It also happens to be the better source:
/// `mouseMovedHandler` reports the device's own raw delta, which Apple's header
/// describes as not affected by mouse sensitivity settings, and it fires at the
/// device's report rate instead of the display-refresh bursts `NSEvent` arrives
/// in. Measured: 8.1 ms median between deltas from a 125 Hz built-in trackpad,
/// 1.0 ms from a 1000 Hz mouse.
///
/// Every attached mouse gets a handler, not just `GCMouse.current`. Both the
/// built-in trackpad and an external mouse enumerate as `GCMouse`, a player can
/// have a hand on either, and the deltas merge the way the system pointer merges
/// them. Nothing here reads `GCMouseDidStopBeingCurrent` for that reason:
/// delivery is not tied to which device was actuated last.
///
/// `GCMouseInput` gives no position and no timestamp. Apple's header says to use
/// `NSEvent.mouseLocation` for position, which belongs to whoever needs absolute
/// coordinates, not here. This type does deltas and device lifecycle. It applies
/// no scaling, no sign flip, and no accumulation, so the caller's callback sees
/// exactly what the device reported.
///
/// `GCMouse`, `GCMouseInput`, and notification tokens have no useful Sendable
/// declarations. This wrapper is `@unchecked Sendable` because every
/// GameController property access happens while `storage` is locked, and the one
/// path that runs without the lock, the installed delta handler, touches nothing
/// but atomics and the injected callback.
public final class GCMouseSource: @unchecked Sendable {
    /// One raw delta, `x` then `y`, called on this type's private queue rather
    /// than the main actor.
    public typealias DeltaHandler = @Sendable (Double, Double) -> Void

    /// What the installed handler captures.
    ///
    /// It holds no reference back to the source, so a delta costs one strong
    /// capture, one clock read, four relaxed atomics, & the call. Capturing
    /// `self` weakly would put a weak load on a path that runs a thousand times
    /// a second, & reading a stored closure through a lock would put the
    /// mouse behind whatever else wanted that lock.
    private final class Delivery: Sendable {
        private let forward: DeltaHandler
        /// Zero while stopped. Nonzero values identify one start/stop cycle so a
        /// late stop cannot switch off the cycle that replaced it.
        private let session = Atomic<UInt64>(0)
        private let deltas = Atomic<Int>(0)
        private let strays = Atomic<Int>(0)
        /// Uptime nanoseconds of the newest delta & of the first delta in its
        /// run. `GCMouseInput` stamps nothing, so this is the only record of
        /// when GameController delivered, & it's what lets a late AppKit
        /// event be compared against the moment it happened.
        private let lastDelta = Atomic<UInt64>(0)
        private let runStart = Atomic<UInt64>(0)

        private static let pauseNanoseconds = UInt64(GCMouseActivity.pause * 1_000_000_000)

        init(forward: @escaping DeltaHandler) {
            self.forward = forward
        }

        func receive(_ deltaX: Float, _ deltaY: Float) {
            guard session.load(ordering: .relaxed) != 0 else {
                strays.wrappingAdd(1, ordering: .relaxed)
                return
            }
            // `CLOCK_UPTIME_RAW` is the clock behind `NSEvent.timestamp`.
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let previous = lastDelta.exchange(now, ordering: .relaxed)
            if now &- previous > Self.pauseNanoseconds {
                runStart.store(now, ordering: .relaxed)
            }
            deltas.wrappingAdd(1, ordering: .relaxed)
            forward(Double(deltaX), Double(deltaY))
        }

        /// Three loads, not one snapshot. A delta landing between them leaves
        /// the reader one delta behind on one field, which every comparison
        /// made with this tolerates.
        func activity() -> GCMouseActivity {
            GCMouseActivity(
                deltas: deltas.load(ordering: .relaxed),
                lastDeltaAt: Double(lastDelta.load(ordering: .relaxed)) / 1_000_000_000,
                runStartedAt: Double(runStart.load(ordering: .relaxed)) / 1_000_000_000)
        }

        func begin(session: UInt64) {
            self.session.store(session, ordering: .relaxed)
        }

        /// Ends `session` only if it is still the running one. A plain store
        /// would let a stop that was still draining the queue turn off the start
        /// that came after it.
        func end(session: UInt64) {
            _ = self.session.compareExchange(expected: session,
                                             desired: 0,
                                             ordering: .relaxed)
        }

        func counts() -> (deltas: Int, strays: Int) {
            (deltas.load(ordering: .relaxed), strays.load(ordering: .relaxed))
        }
    }

    /// Reference storage prevents Objective-C references from being transferred
    /// out of an `inout sending` mutex region; the mutex still guards every
    /// property access.
    private final class Storage: @unchecked Sendable {
        var mice: [ObjectIdentifier: GCMouse] = [:]
        var observers: [NSObjectProtocol] = []
        var session: UInt64 = 0
        var nextSession: UInt64 = 1
        /// Devices already reported. Every pointer capture re-attaches every
        /// mouse, so without this `INP-030` repeated on each Command-Tab back.
        var announced: Set<ObjectIdentifier> = []
    }

    /// Where every attached mouse delivers. `GCDevice.handlerQueue` defaults to
    /// the main queue, which would put a 1000 Hz mouse behind SwiftUI layout and
    /// throw away the whole reason for using GameController. One queue for all
    /// mice, so deltas from two devices stay ordered against each other and the
    /// callback never runs concurrently with itself.
    private let queue = DispatchQueue(label: "com.rootbloader.serval.gc-mouse",
                                      qos: .userInteractive)
    private let storage = Mutex(Storage())
    private let delivery: Delivery
    /// Written under the storage lock on attach and detach, read without it.
    private let attachedDevices = Atomic<Int>(0)

    /// The callback is fixed at init rather than set through a `start(onDelta:)`
    /// parameter so the delta path can read it from an immutable stored property
    /// with no synchronisation at all. Start and stop only decide whether
    /// deltas flow.
    public init(onDelta: @escaping DeltaHandler) {
        delivery = Delivery(forward: onDelta)
    }

    deinit {
        stop()
    }

    /// Whether GameController can see a mouse worth listening to at all.
    ///
    /// Asks the framework rather than this type's own records, so a caller can
    /// use it to choose an input path before calling ``start()``.
    public var isAvailable: Bool {
        GCMouse.mice().contains { $0.mouseInput != nil }
    }

    public var statistics: GCMouseStatistics {
        let counts = delivery.counts()
        return GCMouseStatistics(deltasReceived: counts.deltas,
                                 deltasWhileStopped: counts.strays,
                                 attachedDevices: attachedDevices.load(ordering: .relaxed))
    }

    /// When deltas last arrived. See ``GCMouseActivity``.
    public var activity: GCMouseActivity {
        delivery.activity()
    }

    // MARK: Lifecycle

    /// Begins delivery, for pointer capture engaging. Calling it while already
    /// running does nothing.
    public func start() {
        let session = storage.withLock { storage -> UInt64? in
            guard storage.session == 0 else { return nil }
            storage.session = storage.nextSession
            storage.nextSession &+= 1
            if storage.nextSession == 0 { storage.nextSession = 1 }
            return storage.session
        }
        guard let session else { return }

        // Before any handler goes on, so a delta cannot arrive while the gate
        // still reads stopped and land in the stray counter.
        delivery.begin(session: session)

        let center = NotificationCenter.default
        let connected = center.addObserver(
            forName: .GCMouseDidConnect,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let mouse = notification.object as? GCMouse else { return }
            self?.attach(mouse)
        }
        // A mouse can become current without a connect notification this source
        // saw, so treat it as another chance to attach. Already-attached devices
        // fall out in `attach`.
        let becameCurrent = center.addObserver(
            forName: .GCMouseDidBecomeCurrent,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let mouse = notification.object as? GCMouse else { return }
            self?.attach(mouse)
        }
        let disconnected = center.addObserver(
            forName: .GCMouseDidDisconnect,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let mouse = notification.object as? GCMouse else { return }
            self?.detach(mouse)
        }

        let shouldRemove = storage.withLock { storage -> Bool in
            guard storage.session == session else { return true }
            storage.observers = [connected, becameCurrent, disconnected]
            return false
        }
        if shouldRemove {
            for observer in [connected, becameCurrent, disconnected] {
                center.removeObserver(observer)
            }
            return
        }

        for mouse in GCMouse.mice() {
            attach(mouse)
        }
    }

    /// Ends delivery, for pointer capture releasing. Safe to call twice, and
    /// safe to call from `deinit`.
    ///
    /// Every installed `mouseMovedHandler` is cleared here. Leaving one in place
    /// would leave GameController holding a closure that keeps counting, and
    /// calling out, long after the stream that wanted it ended.
    public func stop() {
        let stopped = storage.withLock {
            storage -> (session: UInt64, observers: [NSObjectProtocol])? in
            guard storage.session != 0 else { return nil }
            let session = storage.session
            storage.session = 0
            let observers = storage.observers
            storage.observers.removeAll(keepingCapacity: true)
            for mouse in storage.mice.values {
                Self.clearHandler(mouse)
            }
            storage.mice.removeAll(keepingCapacity: true)
            attachedDevices.store(0, ordering: .relaxed)
            return (session, observers)
        }
        guard let stopped else { return }

        let center = NotificationCenter.default
        for observer in stopped.observers {
            center.removeObserver(observer)
        }

        // Close the gate from the queue, not from here. GameController may have
        // already enqueued a block for a delta it read a moment before the
        // handler went nil; the queue is serial, so that block runs first and
        // still counts as an ordinary delta. Closing the gate synchronously
        // would file those as strays and turn the zero-or-bug counter into a
        // counter that ticks on every normal stop.
        queue.async { [delivery, session = stopped.session] in
            delivery.end(session: session)
        }
    }

    // MARK: Devices

    private func attach(_ mouse: GCMouse) {
        let attached = storage.withLock { storage -> (name: String, count: Int)? in
            guard storage.session != 0 else { return nil }
            let key = ObjectIdentifier(mouse)
            guard storage.mice[key] == nil, let input = mouse.mouseInput else { return nil }

            mouse.handlerQueue = queue
            input.mouseMovedHandler = { [delivery] _, deltaX, deltaY in
                delivery.receive(deltaX, deltaY)
            }
            storage.mice[key] = mouse
            let count = storage.mice.count
            attachedDevices.store(count, ordering: .relaxed)
            guard storage.announced.insert(key).inserted else { return nil }
            return (Self.name(of: mouse), count)
        }
        guard let attached else { return }
        ServalLog.event(.mouseDevice,
                        "attached \(attached.name), \(attached.count) delivering")
    }

    private func detach(_ mouse: GCMouse) {
        let detached = storage.withLock { storage -> (name: String, count: Int)? in
            guard let removed = storage.mice.removeValue(forKey: ObjectIdentifier(mouse)) else {
                return nil
            }
            storage.announced.remove(ObjectIdentifier(mouse))
            Self.clearHandler(removed)
            let count = storage.mice.count
            attachedDevices.store(count, ordering: .relaxed)
            return (Self.name(of: removed), count)
        }
        guard let detached else { return }
        ServalLog.event(.mouseDevice,
                        "detached \(detached.name), \(detached.count) delivering")
    }

    private static func clearHandler(_ mouse: GCMouse) {
        mouse.mouseInput?.mouseMovedHandler = nil
    }

    /// `vendorName` is documented as optional and not unique, which is fine for
    /// a log line naming which device started or stopped.
    private static func name(of mouse: GCMouse) -> String {
        mouse.vendorName ?? mouse.productCategory
    }
}

/// Decides which source sends each sample of game motion while GameController
/// lists a mouse: that GameController has stopped delivering while AppKit is
/// still reporting, that it has started again, & which of the two owes the
/// host a sample that happened on one side of a handover & arrived on the
/// other.
///
/// GameController is chosen as the source because it lists a mouse, not
/// because movement is arriving from it, so nothing else notices it going
/// quiet.
///
/// ### Silence is judged on when things happened
///
/// The two sources reach this app at different delays. GameController's
/// handler runs on its own queue within a millisecond of the device report.
/// AppKit's event waits for the main thread, which a 240 fps decode can hold
/// 100 ms behind. GameController's delta count compared against the moment
/// an AppKit sample is *processed* would therefore read a stopped hand as a
/// dead source: the count has stopped rising while the backlog of AppKit
/// samples from before the stop is still draining, & the rest of that backlog
/// would go to the host a second time.
///
/// So a sample is evidence only when GameController has delivered nothing
/// since the sample's own `NSEvent.timestamp`. Silence is a run of those:
/// at least ``samples`` of them, across at least ``span`` of event time, with
/// no pause longer than ``longestPause`` between two & no GameController
/// delta since the first. A stopped hand can't pass it, because every sample
/// in its backlog is older than GameController's last delta. A live 1000 Hz
/// mouse delivers about a hundred deltas in that span & the 125 Hz trackpad
/// about twelve.
///
/// ### Nothing is sent twice or dropped at a handover
///
/// The run's movement was ignored while it was being judged, so the fallback
/// hands all of it back as one delta. From then on AppKit owns every sample
/// newer than GameController's last delta, & nothing older: that part
/// GameController sent.
///
/// The way back is timed, not counted: fifty deltas are 6 ms of an 8 kHz
/// mouse & 400 ms of a 125 Hz trackpad. GameController returns once it has
/// delivered for ``revivalSpan`` without a pause & is delivering the
/// movement AppKit is reporting now. AppKit keeps every sample that happened up
/// to the moment GameController took over, because GameController's copies of
/// those were dropped while it had no authority.
///
/// Both sources send device counts (see
/// ``StreamInputController/unacceleratedMotion(of:)``), so a handover changes
/// who sends & not how far a movement goes.
struct GameControllerSilence {
    static let span: TimeInterval = 0.1
    static let samples = 8
    /// The longest gap between two samples of one run, in event time. Wider
    /// than ``span`` because AppKit merges queued motion into one event while
    /// GameController is the source, & a main thread 200 ms behind then
    /// delivers one sample per stall.
    static let longestPause: TimeInterval = 0.25
    /// How long GameController has to deliver without a pause before games go
    /// back to it. Six deltas of a 125 Hz trackpad, 400 of an 8 kHz mouse.
    static let revivalSpan: TimeInterval = 0.05
    /// Fewer than this is a stray, whatever time it spans.
    static let revivalDeltas = 3
    /// How far behind an AppKit sample GameController's newest delta may be
    /// & still count as delivering that movement: two reports of a 125 Hz
    /// device, with room for its handler queue.
    static let revivalCurrency: TimeInterval = 0.02

    /// What one handover looked like, for its log line.
    struct Flip: Equatable {
        /// How far behind the main thread was: the gap between the sample
        /// that decided it happening & being processed.
        var mainLateness: TimeInterval
        /// AppKit samples in the silent run, or sent while GameController was
        /// away.
        var appKitSamples: Int
        /// GameController deltas since the run began (zero by definition), or
        /// since it went silent.
        var gameControllerDeltas: Int
        var gameControllerDeltasInAll: Int
        /// Event time the run covered, or how long GameController has been
        /// delivering.
        var span: TimeInterval
        /// The run's summed movement, which the fallback sends. Zero on the
        /// way back.
        var carriedX = 0.0
        var carriedY = 0.0
    }

    /// What the AppKit path does with one sample of game motion.
    enum Verdict: Equatable {
        /// GameController sent this movement, or will. Send nothing.
        case covered
        /// AppKit is the source. Send the sample.
        case send
        /// GameController is the source again, but this sample happened
        /// before it took over. Send it past the source gate.
        case carry
        /// GameController went silent. Move to AppKit & send the run's
        /// summed movement, this sample included.
        case fellBack(Flip)
        /// GameController is delivering again. Send this sample, then move
        /// back.
        case revived(Flip)
    }

    /// Set while GameController lists a mouse but isn't delivering its
    /// movement.
    private(set) var isSilent = false

    /// Whether the next samples have to arrive one per device report.
    ///
    /// AppKit merges queued motion while GameController is the source, & a
    /// merged event's unaccelerated movement is its last report's alone, so a
    /// run summed from merged events would hand back a fraction of the
    /// distance. True from the second sample of a run, & after a takeover
    /// until the samples AppKit still owes have drained.
    var needsEveryEvent: Bool {
        (run?.count ?? 0) >= 2 || awaitsCarry
    }

    private struct Run {
        var first: TimeInterval
        var last: TimeInterval
        var count = 1
        var sumX: Double
        var sumY: Double
    }

    private var run: Run?
    /// GameController sent everything up to here. An AppKit sample at or
    /// before it is a copy.
    private var coveredUntil: TimeInterval = 0
    /// AppKit owes the host every sample up to here, GameController
    /// everything after.
    private var appKitOwnsUntil: TimeInterval = 0
    private var awaitsCarry = false
    private var silencedAt: TimeInterval = 0
    private var deltasWhenSilenced = 0
    private var samplesWhileSilent = 0

    /// Whether GameController already sent the movement an event stamped
    /// `eventTime` carries.
    func hasCovered(_ eventTime: TimeInterval) -> Bool {
        eventTime > 0 && eventTime <= coveredUntil
    }

    /// One AppKit sample of game motion, in device counts, stamped with when
    /// it happened (`eventTime`) & when it's being processed (`now`).
    ///
    /// `judgesSilence` is false while Serval isn't the active app:
    /// GameController delivers to the front app, so silence behind another
    /// one is expected.
    mutating func appKitSample(deltaX: Double,
                               deltaY: Double,
                               eventTime: TimeInterval,
                               now: TimeInterval,
                               activity: GCMouseActivity,
                               judgesSilence: Bool) -> Verdict {
        // An event with no stamp happened when it was processed, as far as
        // anything here can tell.
        let happened = eventTime > 0 ? eventTime : now
        if happened <= coveredUntil { return .covered }

        if isSilent {
            samplesWhileSilent += 1
            let since = max(activity.runStartedAt, silencedAt)
            if activity.lastDeltaAt - since >= Self.revivalSpan,
               activity.deltas - deltasWhenSilenced >= Self.revivalDeltas,
               activity.lastDeltaAt >= happened - Self.revivalCurrency {
                isSilent = false
                run = nil
                gameControllerTookOver(at: now)
                return .revived(Flip(
                    mainLateness: max(now - happened, 0),
                    appKitSamples: samplesWhileSilent,
                    gameControllerDeltas: activity.deltas - deltasWhenSilenced,
                    gameControllerDeltasInAll: activity.deltas,
                    span: activity.lastDeltaAt - since))
            }
            return .send
        }

        if happened <= appKitOwnsUntil { return .carry }
        awaitsCarry = false

        guard judgesSilence else {
            run = nil
            return .covered
        }
        guard deltaX != 0 || deltaY != 0 else { return .covered }
        // GameController has delivered since this sample happened, so it's
        // alive, whatever its count did while this sample waited.
        guard activity.lastDeltaAt < happened else {
            run = nil
            return .covered
        }

        if var current = run, activity.lastDeltaAt < current.first {
            // A straggler from before the run is evidence of nothing new.
            guard happened >= current.last else { return .covered }
            if happened - current.last <= Self.longestPause {
                current.last = happened
                current.count += 1
                current.sumX += deltaX
                current.sumY += deltaY
                run = current
                guard current.count >= Self.samples,
                      happened - current.first >= Self.span else { return .covered }
                isSilent = true
                run = nil
                silencedAt = now
                deltasWhenSilenced = activity.deltas
                samplesWhileSilent = 0
                coveredUntil = max(coveredUntil, activity.lastDeltaAt)
                return .fellBack(Flip(
                    mainLateness: max(now - happened, 0),
                    appKitSamples: current.count,
                    gameControllerDeltas: 0,
                    gameControllerDeltasInAll: activity.deltas,
                    span: happened - current.first,
                    carriedX: current.sumX,
                    carriedY: current.sumY))
            }
        }
        run = Run(first: happened, last: happened, sumX: deltaX, sumY: deltaY)
        return .covered
    }

    /// GameController became the sender at `now`, for any reason: it revived,
    /// a mouse connected, or the transport came back to ordinary motion.
    /// AppKit still owes whatever happened before.
    mutating func gameControllerTookOver(at now: TimeInterval) {
        appKitOwnsUntil = max(appKitOwnsUntil, now)
        awaitsCarry = true
        run = nil
    }

    /// GameController stopped being the sender, having sent everything up to
    /// its newest delta.
    mutating func gameControllerStopped(lastDeltaAt: TimeInterval) {
        coveredUntil = max(coveredUntil, lastDeltaAt)
        awaitsCarry = false
        run = nil
    }

    /// Drops the run being judged, for a capture that ended. What each source
    /// owns is kept: it's stated in event time, which a new capture doesn't
    /// change.
    mutating func reset() {
        run = nil
    }
}

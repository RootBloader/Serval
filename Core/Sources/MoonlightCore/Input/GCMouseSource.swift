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
    /// capture, two relaxed atomics, and the call. Capturing `self` weakly would
    /// put a weak load on a path that runs a thousand times a second, and
    /// reading a stored closure through a lock would put the mouse behind
    /// whatever else wanted that lock.
    private final class Delivery: Sendable {
        private let forward: DeltaHandler
        /// Zero while stopped. Nonzero values identify one start/stop cycle so a
        /// late stop cannot switch off the cycle that replaced it.
        private let session = Atomic<UInt64>(0)
        private let deltas = Atomic<Int>(0)
        private let strays = Atomic<Int>(0)

        init(forward: @escaping DeltaHandler) {
            self.forward = forward
        }

        func receive(_ deltaX: Float, _ deltaY: Float) {
            guard session.load(ordering: .relaxed) != 0 else {
                strays.wrappingAdd(1, ordering: .relaxed)
                return
            }
            deltas.wrappingAdd(1, ordering: .relaxed)
            forward(Double(deltaX), Double(deltaY))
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

/// Decides that GameController has stopped delivering a mouse's movement
/// while AppKit is still reporting it.
///
/// GameController is chosen as the source because it lists a mouse, not
/// because movement is arriving from it, so nothing else notices it going
/// quiet. Silence here is a run of AppKit samples with movement, at least
/// ``samples`` of them across at least ``span``, with no pause between two of
/// them longer than ``span`` and no change in GameController's delta count
/// throughout. A 1000 Hz mouse delivers about a hundred deltas in that span
/// and the 125 Hz trackpad about twelve, so a live source cannot pass it.
struct GameControllerSilence {
    static let span: TimeInterval = 0.1
    static let samples = 8

    private var deltas: Int?
    private var start: TimeInterval = 0
    private var last: TimeInterval = 0
    private var count = 0

    /// One AppKit sample with movement, and GameController's delta count at
    /// the time. True once the run is long enough to call it silence.
    mutating func appKitMoved(gameControllerDeltas: Int, at now: TimeInterval) -> Bool {
        if deltas != gameControllerDeltas || now - last > Self.span {
            deltas = gameControllerDeltas
            start = now
            last = now
            count = 1
            return false
        }
        last = now
        count += 1
        return count >= Self.samples && now - start >= Self.span
    }

    mutating func reset() {
        deltas = nil
        count = 0
    }
}

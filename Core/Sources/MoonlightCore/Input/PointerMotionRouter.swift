import Foundation
import Synchronization

/// Decides what happens to one relative pointer sample without leaving the
/// thread that produced it.
///
/// Mouse deltas arrive on AppKit's event thread, and when a controller is
/// driving the pointer they arrive on GameController's handler queue instead.
/// Everything that decides where a delta should go lives on the main actor: the
/// pointer mode, whether Cursor Sync is carrying motion through Moonlight's
/// virtual absolute cursor, which edge the host says its cursor is pinned
/// against, and which ownership generation that answer belongs to. Asking the
/// main actor per sample would put a scheduling hop, and its latency, in front
/// of every mouse event.
///
/// So the main actor pushes the answer down instead of being asked for it. It
/// calls ``publish(_:)`` whenever any of that state changes, and the sample
/// path only ever reads.
///
/// The published state is stored as one `UInt64`. `Atomic` needs
/// `AtomicRepresentable` and a five-field struct is not, so the choice was a
/// packed word or a `Mutex`. The word won: a single 64-bit load can't tear, it
/// can't be contended, and the main actor publishing a new policy never waits
/// behind a mouse event that is mid-decision. What it costs is that sensitivity
/// stops being a full `Double`. It is stored in 25 bits with a quantum of
/// 2^-22, so a slider value that isn't a multiple of that comes back rounded by
/// less than a millionth. Bit fields, low to high:
///
/// ```text
///  0...1    transport
///  2        delta source
///  3...6    host edges, one bit each for left, right, top, bottom
///  7...38   Cursor Sync ownership generation
///  39...63  sensitivity, unsigned fixed point with 22 fractional bits
/// ```
///
/// The router deliberately handles only the ordinary relative packet. The
/// normalized, absolute, and suspended transports all need main-actor state
/// this word doesn't carry (the rendered viewport, the client cursor position,
/// the edge alignment gate), so ``submit(deltaX:deltaY:from:)`` reports
/// ``SubmitOutcome/deferToMainActor`` and the caller forwards to the existing
/// chain unchanged.
public final class PointerMotionRouter: Sendable {

    /// How pointer motion is reaching the host at this moment.
    public enum Transport: UInt8, Sendable, Hashable {
        /// The plain relative mouse packet. The only transport this router
        /// sends for itself.
        case ordinary = 0
        /// Cursor Sync's normalized desktop cursor, which turns deltas into
        /// positions in Moonlight's virtual absolute plane. It needs the
        /// rendered viewport, so it stays on the main actor.
        case normalized = 1
        /// Absolute pointer mode, which reports where the cursor is rather
        /// than how far it moved.
        case absolute = 2
        /// Nothing should be sent: no stream, no capture, or a handoff in
        /// progress. It still defers rather than dropping, because the reason
        /// for the suspension is what decides whether the sample is worth
        /// logging, and that reason is main-actor state.
        case suspended = 3
    }

    /// Which transport's deltas are authoritative right now.
    ///
    /// A switch between the two leaves the losing side's thread mid-flight.
    /// Stamping every sample with its origin lets the router drop what the old
    /// transport is still producing instead of interleaving two streams of
    /// motion into one host cursor.
    public enum DeltaSource: UInt8, Sendable, Hashable {
        case appKit = 0
        case gameController = 1
    }

    /// Which edges the host cursor is currently pinned against.
    ///
    /// A set rather than one ``CursorSyncEdge`` because a cursor in a corner is
    /// pinned against two edges at once, and which of the two a diagonal sample
    /// crosses isn't known until the sample arrives.
    public struct HostEdges: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8

        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }

        public static let left = HostEdges(rawValue: 1 << 0)
        public static let right = HostEdges(rawValue: 1 << 1)
        public static let top = HostEdges(rawValue: 1 << 2)
        public static let bottom = HostEdges(rawValue: 1 << 3)

        public init(_ edge: CursorSyncEdge) {
            switch edge {
            case .left: self = .left
            case .right: self = .right
            case .top: self = .top
            case .bottom: self = .bottom
            case .none: self = []
            }
        }

        /// Bit test written out rather than deferred to `SetAlgebra`, so this
        /// overload can never resolve back to itself.
        public func contains(_ edge: CursorSyncEdge) -> Bool {
            let member = HostEdges(edge).rawValue
            return member != 0 && rawValue & member == member
        }
    }

    /// Everything the sample path is allowed to know, as one immutable value.
    ///
    /// It is a snapshot and not a set of separate fields for a reason: a reader
    /// that saw a new transport beside a stale generation, or new edges beside
    /// the old sensitivity, would act on a policy that never existed. Publishing
    /// the whole thing in one store makes that combination unreachable.
    public struct PolicySnapshot: Sendable, Equatable {
        public let transport: Transport
        public let deltaSource: DeltaSource
        /// Rounded to the packed word's quantum, ``sensitivityQuantum``.
        public let sensitivity: Double
        public let hostEdges: HostEdges
        /// The Cursor Sync ownership generation this policy belongs to. It
        /// rides along so a pending edge crossing can be dated, and dropped
        /// when the main actor drains it into a generation that has moved on.
        public let generation: UInt32

        /// The default is deliberately suspended, so a router nobody has
        /// published to yet defers every sample instead of sending under a
        /// policy that was never decided.
        public init(transport: Transport = .suspended,
                    deltaSource: DeltaSource = .appKit,
                    sensitivity: Double = 1,
                    hostEdges: HostEdges = [],
                    generation: UInt32 = 0) {
            self.transport = transport
            self.deltaSource = deltaSource
            self.sensitivity = Self.quantized(sensitivity)
            self.hostEdges = hostEdges
            self.generation = generation
        }

        /// The smallest sensitivity difference the packed word can represent.
        public static let sensitivityQuantum = 1 / sensitivityScale

        private static let sensitivityFractionBits: UInt64 = 22
        private static let sensitivityScale = Double(1 << sensitivityFractionBits)
        private static let sensitivityShift: UInt64 = 39
        private static let sensitivityMaximum: UInt64 = (1 << 25) - 1
        private static let generationShift: UInt64 = 7
        private static let edgesShift: UInt64 = 3
        private static let sourceShift: UInt64 = 2

        var packed: UInt64 {
            UInt64(transport.rawValue)
                | UInt64(deltaSource.rawValue) << Self.sourceShift
                | UInt64(hostEdges.rawValue & 0b1111) << Self.edgesShift
                | UInt64(generation) << Self.generationShift
                | Self.encodedSensitivity(sensitivity) << Self.sensitivityShift
        }

        init(packed: UInt64) {
            transport = Transport(rawValue: UInt8(packed & 0b11)) ?? .suspended
            deltaSource = (packed >> Self.sourceShift) & 1 == 0 ? .appKit : .gameController
            hostEdges = HostEdges(rawValue: UInt8((packed >> Self.edgesShift) & 0b1111))
            generation = UInt32((packed >> Self.generationShift) & 0xFFFF_FFFF)
            sensitivity = Double((packed >> Self.sensitivityShift) & Self.sensitivityMaximum)
                / Self.sensitivityScale
        }

        /// What ``sensitivity`` becomes once it has been through the word, so
        /// a published snapshot and the one a reader decodes compare equal.
        private static func quantized(_ value: Double) -> Double {
            Double(encodedSensitivity(value)) / sensitivityScale
        }

        /// Non-finite and non-positive values fall back to 1 the same way
        /// ``PointerInputConfiguration`` does, rather than silently sending a
        /// dead pointer.
        private static func encodedSensitivity(_ value: Double) -> UInt64 {
            guard value.isFinite, value > 0 else { return UInt64(sensitivityScale) }
            let scaled = (value * sensitivityScale).rounded()
            return UInt64(min(max(scaled, 0), Double(sensitivityMaximum)))
        }
    }

    /// What the router did with one sample.
    public enum SubmitOutcome: Sendable, Hashable {
        /// Accepted and applied. The sink saw a packet unless sensitivity left
        /// the sample below a whole unit on both axes, in which case the
        /// fraction is held for the next one.
        case sent
        /// From a transport that is no longer authoritative. Dropped.
        case ignored
        /// The router doesn't own this transport. The caller forwards the
        /// sample to the existing main-actor chain.
        case deferToMainActor
        /// The sample pushed outward through an edge the host cursor is pinned
        /// against. ``takePendingEdgeCrossing()`` now has the crossing waiting
        /// for the main actor, & the outward part of the sample waits with it:
        /// ``sendWithheldMotion()`` sends it when the handoff is refused,
        /// ``discardWithheldMotion()`` drops it when the pointer leaves. The
        /// part along the edge was sent.
        case crossedEdge
    }

    /// One outward crossing, left for the main actor to complete.
    ///
    /// The perpendicular coordinate isn't here on purpose. Serval's existing
    /// release path takes it from the host's last reported cursor position,
    /// not from the delta, so carrying a second axis would only invite the two
    /// answers to disagree.
    public struct PendingEdgeCrossing: Sendable, Equatable {
        public let edge: CursorSyncEdge
        /// The ownership generation the crossing happened in. A drain that
        /// finds an older generation is looking at a handoff that has already
        /// been overtaken.
        public let generation: UInt32
        /// How far past the edge the sample pushed, in the sample's own unit
        /// (device counts for game motion), kept to 1/1024 of one. Rounding
        /// it to whole units would erase a slow crossing, & a slow crossing
        /// is the deliberate one somebody makes when they mean to leave the
        /// stream.
        public let outwardDistance: Double

        public init(edge: CursorSyncEdge, generation: UInt32, outwardDistance: Double) {
            self.edge = edge
            self.generation = generation
            self.outwardDistance = Self.quantized(outwardDistance)
        }

        private static let distanceFractionBits: UInt64 = 10
        private static let distanceScale = Double(1 << distanceFractionBits)
        private static let distanceShift: UInt64 = 35
        private static let distanceMaximum: UInt64 = (1 << 29) - 1
        private static let generationShift: UInt64 = 3

        var packed: UInt64 {
            UInt64(edge.rawValue)
                | UInt64(generation) << Self.generationShift
                | Self.encodedDistance(outwardDistance) << Self.distanceShift
        }

        /// Nil when the slot is empty. ``CursorSyncEdge/none`` is the empty
        /// value, which works because a real crossing always names an edge.
        init?(packed: UInt64) {
            guard let edge = CursorSyncEdge(rawValue: UInt8(packed & 0b111)),
                  edge != .none else { return nil }
            self.edge = edge
            generation = UInt32((packed >> Self.generationShift) & 0xFFFF_FFFF)
            outwardDistance = Double((packed >> Self.distanceShift) & Self.distanceMaximum)
                / Self.distanceScale
        }

        private static func quantized(_ value: Double) -> Double {
            Double(encodedDistance(value)) / distanceScale
        }

        private static func encodedDistance(_ value: Double) -> UInt64 {
            guard value.isFinite else { return distanceMaximum }
            let scaled = (value * distanceScale).rounded()
            return UInt64(min(max(scaled, 0), Double(distanceMaximum)))
        }
    }

    private let sink: any PointerEventSink
    private let policyWord: Atomic<UInt64>
    private let crossingWord = Atomic<UInt64>(0)
    /// The state the fast path can't hold in an atomic.
    ///
    /// ``RelativePointerAccumulator`` keeps its sub-pixel remainders private,
    /// so there is no way to seed a fresh copy from a packed word, and writing
    /// the rounding rule out again here is how the router's arithmetic and the
    /// pipeline's would drift apart. The outward motion a crossing
    /// holds back sits beside it, because two doubles don't fit one word.
    ///
    /// The lock covers the arithmetic & nothing else: the sink is called
    /// after it's released, so no send ever runs with it held. In practice it
    /// is uncontended, because the ``DeltaSource`` gate means one transport is
    /// submitting at a time; it is here for the moment a handover leaves both
    /// threads briefly alive.
    private struct Motion: Sendable {
        var accumulator = RelativePointerAccumulator()
        var withheldX = 0.0
        var withheldY = 0.0
    }

    private let motion = Mutex(Motion())
    private let sentCount = Atomic<Int>(0)
    private let ignoredCount = Atomic<Int>(0)
    private let deferredCount = Atomic<Int>(0)
    private let crossingCount = Atomic<Int>(0)
    /// One bit per ``Transport`` the router was asked to act under since the
    /// last drain.
    ///
    /// The transport a once-a-second sample happens to catch says nothing about
    /// the second it belongs to: motion arrives up to a thousand times in that
    /// window and the policy can move several times inside it. A session that
    /// wandered between a game, the desktop, and absolute mode then averages
    /// into a number describing none of them, which is exactly how one
    /// afternoon's input measurements had to be thrown away. This records every
    /// transport actually seen, so a mixed second reads as mixed.
    private let transportsSeen = Atomic<UInt8>(0)

    public init(sink: any PointerEventSink = MoonlightPointerEventSink(),
                policy: PolicySnapshot = PolicySnapshot()) {
        self.sink = sink
        policyWord = Atomic<UInt64>(policy.packed)
    }

    /// Which transports the router acted under since the last call, then the
    /// window starts over. One character per transport, in the order they are
    /// declared: `o` ordinary, `n` normalized, `a` absolute, `s` suspended.
    /// Empty means no motion reached the router at all.
    ///
    /// Drained by the once-a-second sampler and nobody else, for the same
    /// reason the video window is: a second reader would take half of the
    /// other's window and both would report a fraction of the truth.
    public func takeTransportsSeen() -> String {
        let seen = transportsSeen.exchange(0, ordering: .relaxed)
        let letters: [(Transport, Character)] = [
            (.ordinary, "o"), (.normalized, "n"), (.absolute, "a"), (.suspended, "s"),
        ]
        return String(letters.compactMap { seen & (1 << $0.0.rawValue) != 0 ? $0.1 : nil })
    }

    /// Folds one sample's transport into the open window. Lock-free, on the
    /// same compare-exchange shape as the counters, because this runs on
    /// whichever thread is feeding deltas.
    private func noteTransport(_ transport: Transport) {
        let bit = UInt8(1) << transport.rawValue
        var seen = transportsSeen.load(ordering: .relaxed)
        while seen & bit == 0 {
            let (exchanged, current) = transportsSeen.compareExchange(
                expected: seen, desired: seen | bit, ordering: .relaxed)
            if exchanged { break }
            seen = current
        }
    }

    /// The policy now in force. Reading it costs one relaxed load, so
    /// diagnostics can sample it without perturbing the sample path.
    public var policy: PolicySnapshot {
        PolicySnapshot(packed: policyWord.load(ordering: .relaxed))
    }

    /// Replaces the policy in one store. Called from the main actor whenever
    /// the pointer mode, Cursor Sync ownership, host edge state, sensitivity,
    /// or the authoritative transport changes.
    public func publish(_ snapshot: PolicySnapshot) {
        policyWord.store(snapshot.packed, ordering: .relaxed)
    }

    /// Routes one relative sample.
    ///
    /// `deltaX` is positive to the right and `deltaY` is positive **downward**.
    /// That is `NSEvent.deltaY`'s convention for mouse motion, and it matches
    /// what ``StreamInputController``'s `releaseAtTrackedRelativeEdge` already
    /// tests: it reads a negative `deltaY` as pushing through the top edge and
    /// a positive one as pushing through the bottom. AppKit's scroll deltas run
    /// the other way, so a router that borrowed that sign would hand the cursor
    /// off through the ceiling when the user drove it into the floor.
    ///
    /// The edge check comes before translation on purpose. Motion that leaves
    /// the host display is a handoff, not motion, and sending it first would
    /// push the Windows cursor into a boundary it is already clamped at before
    /// the Mac cursor reappears.
    ///
    /// Only the outward part of a crossing sample is held back, so a cursor
    /// sliding along a pinned edge keeps its movement along that edge on a
    /// delta that also leans outward, while the main actor answers the
    /// crossing.
    public func submit(deltaX: Double,
                       deltaY: Double,
                       from source: DeltaSource) -> SubmitOutcome {
        let policy = PolicySnapshot(packed: policyWord.load(ordering: .relaxed))
        noteTransport(policy.transport)

        guard source == policy.deltaSource else {
            ignoredCount.wrappingAdd(1, ordering: .relaxed)
            return .ignored
        }
        return route(deltaX: deltaX, deltaY: deltaY, under: policy)
    }

    /// Routes a sample whose source lost authority a moment ago but which that
    /// source still owes the host.
    ///
    /// A handover is published at one instant & each source's samples reach
    /// this router at different delays. A sample that happened before the
    /// handover belongs to the old source even when it arrives after, because
    /// the new source's copy of that movement was dropped while it had no
    /// authority. The main actor decides which samples those are, from their
    /// own timestamps; this is how it sends them.
    public func submitCarried(deltaX: Double, deltaY: Double) -> SubmitOutcome {
        let policy = PolicySnapshot(packed: policyWord.load(ordering: .relaxed))
        noteTransport(policy.transport)
        return route(deltaX: deltaX, deltaY: deltaY, under: policy)
    }

    private func route(deltaX: Double,
                       deltaY: Double,
                       under policy: PolicySnapshot) -> SubmitOutcome {
        guard policy.transport == .ordinary else {
            deferredCount.wrappingAdd(1, ordering: .relaxed)
            return .deferToMainActor
        }

        let crossing = Self.outwardEdge(deltaX: deltaX,
                                        deltaY: deltaY,
                                        pinnedTo: policy.hostEdges)
        var inwardX = deltaX
        var inwardY = deltaY
        var outwardX = 0.0
        var outwardY = 0.0
        if crossing.edge != .none {
            // Latest wins. Two crossings before a drain describe the same
            // pinned edge, and the newer sample is the better statement of
            // where the user is taking the cursor.
            crossingWord.store(
                PendingEdgeCrossing(edge: crossing.edge,
                                    generation: policy.generation,
                                    outwardDistance: crossing.distance).packed,
                ordering: .relaxed)
            crossingCount.wrappingAdd(1, ordering: .relaxed)
            // Every outward axis is held back, not only the stronger one: out
            // of a corner both of them push at a clamped boundary.
            if (policy.hostEdges.contains(.left) && deltaX < 0)
                || (policy.hostEdges.contains(.right) && deltaX > 0) {
                outwardX = deltaX
                inwardX = 0
            }
            if (policy.hostEdges.contains(.top) && deltaY < 0)
                || (policy.hostEdges.contains(.bottom) && deltaY > 0) {
                outwardY = deltaY
                inwardY = 0
            }
        }

        let translated = motion.withLock { motion in
            motion.withheldX += outwardX
            motion.withheldY += outwardY
            return motion.accumulator.consume(deltaX: inwardX,
                                              deltaY: inwardY,
                                              sensitivity: policy.sensitivity)
        }
        if translated.x != 0 || translated.y != 0 {
            sink.sendRelativeMotion(translated)
        }
        if crossing.edge != .none {
            return .crossedEdge
        }
        sentCount.wrappingAdd(1, ordering: .relaxed)
        return .sent
    }

    /// Sends the outward motion crossings have held back, for a handoff the
    /// main actor refused. True when there was any.
    ///
    /// A refused edge has nothing beside it, so the pointer stays in the
    /// stream & the push against that edge is ordinary motion after all: a
    /// game reading raw input turns the camera with it whether or not the
    /// Windows cursor can move. Summed across every delta that crossed since
    /// the last drain, so the deltas a second source raised while the main
    /// actor was busy aren't lost either.
    @discardableResult
    public func sendWithheldMotion() -> Bool {
        let policy = PolicySnapshot(packed: policyWord.load(ordering: .relaxed))
        let translated = motion.withLock { motion -> RelativePointerDelta? in
            let deltaX = motion.withheldX
            let deltaY = motion.withheldY
            motion.withheldX = 0
            motion.withheldY = 0
            // Held back as ordinary relative motion, & only that transport
            // can take it.
            guard policy.transport == .ordinary,
                  deltaX != 0 || deltaY != 0 else { return nil }
            return motion.accumulator.consume(deltaX: deltaX,
                                              deltaY: deltaY,
                                              sensitivity: policy.sensitivity)
        }
        guard let translated else { return false }
        if translated.x != 0 || translated.y != 0 {
            sink.sendRelativeMotion(translated)
        }
        return true
    }

    /// Drops the outward motion crossings have held back, for a handoff that
    /// went through: that motion is what carried the pointer out.
    public func discardWithheldMotion() {
        motion.withLock { motion in
            motion.withheldX = 0
            motion.withheldY = 0
        }
    }

    /// Takes the pending crossing and empties the slot in one exchange, so two
    /// drains can't both act on one handoff.
    public func takePendingEdgeCrossing() -> PendingEdgeCrossing? {
        PendingEdgeCrossing(packed: crossingWord.exchange(0, ordering: .relaxed))
    }

    /// Samples accepted and applied, for the session log.
    public var submissionsSent: Int {
        sentCount.load(ordering: .relaxed)
    }

    /// Samples dropped because they came from a transport that had already
    /// lost authority. A number that climbs while the pointer feels fine is
    /// normal during a handover; one that climbs steadily means two transports
    /// think they own the pointer.
    public var submissionsIgnored: Int {
        ignoredCount.load(ordering: .relaxed)
    }

    /// Samples handed back to the main-actor chain.
    public var submissionsDeferred: Int {
        deferredCount.load(ordering: .relaxed)
    }

    /// Outward crossings recorded, whether or not the main actor drained them.
    public var edgeCrossings: Int {
        crossingCount.load(ordering: .relaxed)
    }

    /// Picks the edge this sample pushes hardest through, out of the ones the
    /// host cursor is pinned against. Same rule as the existing release path:
    /// the strongest crossing wins, so a diagonal sample out of a corner leaves
    /// through the side it was mostly heading for. Raw deltas, not scaled ones,
    /// because sensitivity is a positive factor common to both axes and can't
    /// change which of them is larger. Returns ``CursorSyncEdge/none`` when
    /// nothing crossed, including for a NaN delta, whose comparisons are all
    /// false.
    private static func outwardEdge(
        deltaX: Double,
        deltaY: Double,
        pinnedTo edges: HostEdges
    ) -> (edge: CursorSyncEdge, distance: Double) {
        var edge = CursorSyncEdge.none
        var distance = 0.0
        if edges.contains(.left), deltaX < 0, -deltaX > distance {
            edge = .left
            distance = -deltaX
        }
        if edges.contains(.right), deltaX > 0, deltaX > distance {
            edge = .right
            distance = deltaX
        }
        if edges.contains(.top), deltaY < 0, -deltaY > distance {
            edge = .top
            distance = -deltaY
        }
        if edges.contains(.bottom), deltaY > 0, deltaY > distance {
            edge = .bottom
            distance = deltaY
        }
        return (edge, distance)
    }
}

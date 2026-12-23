import Foundation

/// The small, host-independent wire vocabulary used by Cursor Sync.
///
/// The packet is intentionally fixed-width and little-endian. Cursor state is
/// latest-wins telemetry; ownership packets are reliable control messages.
/// Both travel on Caracal's existing encrypted control connection.
public enum CursorSyncPacketKind: UInt8, Sendable, Hashable {
    case position = 1
    case capabilities = 2
    case acquire = 3
    case acquireAck = 4
    case release = 5
    case edge = 6
    // 7 was `presentation`, a client-authored override of whether Caracal
    // composed the native Windows cursor into the capture. It is retired: the
    // WGC backend that Windows 11 23H2 and later default to accepted the
    // setting and dropped it, so the feature worked only on Desktop
    // Duplication. The number is not reused, so a host still running the old
    // handler ignores what this build sends rather than misreading it.
}

public enum CursorSyncEdge: UInt8, Sendable, Hashable {
    case left = 1
    case right = 2
    case top = 3
    case bottom = 4
    case none = 0
}

public enum CursorSyncFlags {
    public static let cursorHidden: UInt8 = 1 << 0
    public static let cursorClipped: UInt8 = 1 << 1
    public static let handoffSuppressed: UInt8 = 1 << 2
    public static let foregroundFullscreen: UInt8 = 1 << 3
    public static let hostDisabled: UInt8 = 1 << 4
    // Bits 5 and 6 belonged to the retired presentation packet. Left unused
    // rather than reassigned, for the same reason kind 7 is.
}

/// A 20-byte Cursor Sync message.
public struct CursorSyncPacket: Sendable, Equatable, Hashable {
    public static let encodedLength = 20

    public var kind: CursorSyncPacketKind
    public var flags: UInt8
    public var edge: CursorSyncEdge
    public var generation: UInt32
    public var sequence: UInt32
    /// Normalized coordinates in the host's captured output, 0...65535.
    /// Y is always top-left origin, matching Windows `GetCursorPos` and the
    /// existing absolute mouse protocol.
    public var x: UInt32
    public var y: UInt32

    public init(kind: CursorSyncPacketKind,
                flags: UInt8 = 0,
                edge: CursorSyncEdge = .none,
                generation: UInt32 = 0,
                sequence: UInt32 = 0,
                x: UInt32 = 0,
                y: UInt32 = 0) {
        self.kind = kind
        self.flags = flags
        self.edge = edge
        self.generation = generation
        self.sequence = sequence
        self.x = min(x, 65_535)
        self.y = min(y, 65_535)
    }

    public func encoded() -> Data {
        var data = Data(capacity: Self.encodedLength)
        data.append(kind.rawValue)
        data.append(flags)
        data.append(edge.rawValue)
        data.append(0)
        appendLittleEndian(generation, to: &data)
        appendLittleEndian(sequence, to: &data)
        appendLittleEndian(x, to: &data)
        appendLittleEndian(y, to: &data)
        return data
    }

    public init?(encoded data: Data) {
        guard data.count == Self.encodedLength,
              let kind = CursorSyncPacketKind(rawValue: data[0]),
              let edge = CursorSyncEdge(rawValue: data[2]) else {
            return nil
        }
        self.init(kind: kind,
                  flags: data[1],
                  edge: edge,
                  generation: readLittleEndian(data, offset: 4),
                  sequence: readLittleEndian(data, offset: 8),
                  x: readLittleEndian(data, offset: 12),
                  y: readLittleEndian(data, offset: 16))
    }
}

private func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
    var little = value.littleEndian
    withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
}

private func readLittleEndian<T: FixedWidthInteger>(_ data: Data, offset: Int) -> T {
    var value: T = 0
    _ = withUnsafeMutableBytes(of: &value) { destination in
        data.copyBytes(to: destination, from: offset..<(offset + MemoryLayout<T>.size))
    }
    return T(littleEndian: value)
}

public enum CursorSyncOwnership: Sendable, Equatable {
    case macOS
    case placingWindows(generation: UInt32)
    case windows(generation: UInt32)
    case suppressed
}

/// One relative mouse sample expressed in Cursor Sync's normalized, top-left
/// coordinate space. `proposedPosition` is deliberately not clamped so the
/// controller can see a boundary crossing before an absolute packet pins the
/// Windows cursor to the last host pixel.
public struct CursorSyncDesktopMotion: Sendable, Equatable {
    public var proposedPosition: CGPoint
    public var position: CGPoint
}

/// Client-side ownership bookkeeping. It deliberately does not render a
/// cursor or run a timer. The AppKit event path calls it, while the host owns
/// the sampling clock and reports the native Windows position.
@MainActor
public final class CursorSyncCoordinator {
    public private(set) var ownership: CursorSyncOwnership = .macOS
    /// The ownership generation in force, and zero while macOS owns the pointer.
    ///
    /// The same number ``currentGeneration`` gates host telemetry with, exposed
    /// because ``PointerMotionRouter``'s policy snapshot has to carry it: an
    /// edge crossing raised off the main actor is only worth completing if the
    /// generation it was raised against is still the one that is open.
    public var ownershipGeneration: UInt32 { currentGeneration }
    public private(set) var reportsReceived = 0
    public private(set) var transitions = 0
    public private(set) var suppressedTransitions = 0
    public private(set) var handoffSuppressed = false
    /// Flags from the newest state packet in the current ownership generation.
    /// Nil means the host has not described the cursor yet, so motion must stay
    /// on the ordinary relative path.
    public private(set) var latestHostFlags: UInt8?
    /// The newest accepted native Windows cursor position, normalized to the
    /// streamed viewport with a top-left origin. It survives an ordinary
    /// ownership release so a keyboard recapture can align the hidden Mac
    /// cursor without moving Windows somewhere else.
    public private(set) var latestHostPosition: CGPoint?
    /// True only after a state snapshot from the ownership generation now in
    /// force. The retained position above deliberately survives release for a
    /// keyboard restore, but it must not drive live edge decisions during the
    /// gap before a newly acquired generation reports its first state.
    public private(set) var latestHostPositionIsCurrent = false

    /// Serval's virtual desktop cursor. Unlike the 60 Hz host telemetry, this
    /// advances synchronously with every accepted Mac delta. It exists only
    /// while the host reports a visible, unclipped, non-fullscreen cursor.
    public private(set) var clientCursorPosition: CGPoint?
    /// Whether Default pointer mode may use Moonlight's virtual absolute cursor
    /// for this sample. Hidden, clipped, fullscreen, suppressed, unknown, and
    /// non-owned states all stay on ordinary relative input for Raw Input games.
    public var usesNormalizedDesktopMotion: Bool {
        guard enabled,
              case .windows = ownership,
              latestHostPositionIsCurrent,
              !handoffSuppressed,
              let flags = latestHostFlags else { return false }
        return flags & Self.normalizedMotionIncompatibleFlags == 0
    }

    public var enabled = true
    /// Detailed packet tracing is enabled only by Advanced Profiling. The
    /// normal stream keeps counters, never a per-packet history.
    public var detailedDiagnostics = false
    public var onSend: ((CursorSyncPacket) -> Void)?
    public var onTransition: ((CursorSyncOwnership) -> Void)?
    /// The same transitions ``onTransition`` reports, for the controller that
    /// owns this coordinator rather than for its client.
    ///
    /// Two slots and not one because ``onTransition`` is public: anything
    /// holding a coordinator may take it, and ``StreamInputController``'s
    /// motion policy must not stop being republished because something else
    /// wanted the callback first. It also means ownership moving is announced
    /// rather than remembered: a caller that reaches this coordinator without
    /// going through the controller still leaves the published policy true.
    var onOwnershipChange: (() -> Void)?

    private var generation: UInt32 = 0
    private var lastHostSequence: UInt32 = 0
    private var trace: [String] = []

    public init() {}

    /// `point` is normalized to the streamed viewport, with top-left origin.
    public func beginWindows(atTopLeft point: CGPoint) {
        guard enabled else { return }
        generation &+= 1
        lastHostSequence = 0
        latestHostFlags = nil
        latestHostPositionIsCurrent = false
        clientCursorPosition = nil
        ownership = .placingWindows(generation: generation)
        transitions &+= 1
        announceOwnershipChange()
        onSend?(CursorSyncPacket(kind: .acquire,
                                  generation: generation,
                                  x: normalized(point.x),
                                  y: normalized(point.y)))
        record("acquire gen=\(generation) x=\(normalized(point.x)) y=\(normalized(point.y))")
    }

    @discardableResult
    public func acknowledgeWindows(generation: UInt32) -> Bool {
        guard case .placingWindows(let expected) = ownership, expected == generation else { return false }
        ownership = .windows(generation: generation)
        transitions &+= 1
        announceOwnershipChange()
        record("acquire-ack gen=\(generation)")
        return true
    }

    /// Accepts the reliable acknowledgement and its cursor-state snapshot as
    /// one transition. Keeping these together prevents a mouse event between
    /// the acknowledgement and the following capabilities packet from taking
    /// the desktop absolute path with stale game state.
    @discardableResult
    public func acknowledgeWindows(_ packet: CursorSyncPacket) -> Bool {
        guard packet.kind == .acquireAck,
              acknowledgeWindows(generation: packet.generation) else { return false }
        retainHostState(packet)
        return true
    }

    /// Ends an acquire the host explicitly declined without sending a release
    /// for ownership it never took.
    @discardableResult
    public func declineWindows(generation: UInt32) -> Bool {
        guard case .placingWindows(let expected) = ownership, expected == generation else { return false }
        ownership = .macOS
        transitions &+= 1
        announceOwnershipChange()
        record("host-disabled gen=\(generation)")
        return true
    }

    @discardableResult
    public func receiveHostPosition(_ packet: CursorSyncPacket) -> Bool {
        guard packet.kind == .position,
              packet.generation == currentGeneration || packet.generation == 0,
              packet.sequence >= lastHostSequence else { return false }
        lastHostSequence = packet.sequence
        retainHostState(packet)
        reportsReceived &+= 1
        record("position gen=\(packet.generation) seq=\(packet.sequence) x=\(packet.x) y=\(packet.y) flags=\(packet.flags)")
        if packet.flags & CursorSyncFlags.handoffSuppressed != 0 {
            suppressForGame()
        } else if handoffSuppressed {
            resumeAfterGame()
        }
        return true
    }

    @discardableResult
    public func receiveHostCapabilities(_ packet: CursorSyncPacket) -> Bool {
        guard packet.kind == .capabilities,
              packet.generation == currentGeneration || packet.generation == 0 else {
            return false
        }
        retainHostState(packet)
        if packet.flags & CursorSyncFlags.handoffSuppressed != 0 {
            suppressForGame()
        } else if handoffSuppressed {
            resumeAfterGame()
        }
        return true
    }

    @discardableResult
    public func receiveHostEdge(_ packet: CursorSyncPacket) -> Bool {
        guard packet.kind == .edge,
              packet.generation == currentGeneration,
              !handoffSuppressed,
              case .windows = ownership else { return false }
        retainHostState(packet)
        ownership = .macOS
        clientCursorPosition = nil
        transitions &+= 1
        announceOwnershipChange()
        record("edge \(packet.edge.rawValue) gen=\(packet.generation) x=\(packet.x) y=\(packet.y) flags=\(packet.flags)")
        return true
    }

    public func suppressForGame() {
        guard !handoffSuppressed else { return }
        handoffSuppressed = true
        clientCursorPosition = nil
        suppressedTransitions &+= 1
        record("suppressed")
    }

    public func resumeAfterGame() {
        guard handoffSuppressed else { return }
        handoffSuppressed = false
        if hostFlagsAllowNormalizedDesktopMotion {
            clientCursorPosition = latestHostPosition
        }
        record("resumed")
    }

    /// Re-seeds both acquisition and game-to-desktop transitions from one
    /// authoritative normalized point. The controller sends the matching
    /// Moonlight absolute packet before forwarding another desktop delta.
    public func seedClientCursor(atTopLeft point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else {
            clientCursorPosition = nil
            return
        }
        clientCursorPosition = CGPoint(x: clampUnit(point.x),
                                       y: clampUnit(point.y))
    }

    /// Advances the client cursor by a fraction of the current rendered
    /// viewport. The unclamped result lets Serval release on the first crossing;
    /// the clamped point is retained when a button or display edge blocks it.
    public func advanceNormalizedDesktopMotion(deltaX: Double,
                                               deltaY: Double,
                                               viewportWidth: Double,
                                               viewportHeight: Double) -> CursorSyncDesktopMotion? {
        guard usesNormalizedDesktopMotion,
              let current = clientCursorPosition,
              !deltaX.isNaN, !deltaY.isNaN,
              viewportWidth.isFinite, viewportHeight.isFinite,
              viewportWidth > 0, viewportHeight > 0 else { return nil }
        let proposed = CGPoint(x: current.x + deltaX / viewportWidth,
                               y: current.y + deltaY / viewportHeight)
        let position = CGPoint(x: clampUnit(proposed.x),
                               y: clampUnit(proposed.y))
        clientCursorPosition = position
        return CursorSyncDesktopMotion(proposedPosition: proposed,
                                       position: position)
    }

    public func releaseWindows() {
        latestHostPositionIsCurrent = false
        latestHostFlags = nil
        clientCursorPosition = nil
        guard case .windows(let generation) = ownership else {
            if case .placingWindows(let generation) = ownership {
                onSend?(CursorSyncPacket(kind: .release, generation: generation))
                // Giving up an unanswered acquire moves ownership like any other
                // release, so it is counted and announced too. That keeps the
                // router's published policy true whichever way the coordinator
                // is reached.
                ownership = .macOS
                transitions &+= 1
                announceOwnershipChange()
                return
            }
            ownership = .macOS
            return
        }
        onSend?(CursorSyncPacket(kind: .release, generation: generation))
        record("release gen=\(generation)")
        ownership = .macOS
        transitions &+= 1
        announceOwnershipChange()
    }

    public func reset() {
        ownership = .macOS
        handoffSuppressed = false
        lastHostSequence = 0
        latestHostFlags = nil
        latestHostPosition = nil
        latestHostPositionIsCurrent = false
        clientCursorPosition = nil
        announceOwnershipChange()
    }

    /// Returns and clears the detailed trace. It is intentionally empty unless
    /// Advanced Profiling enabled it before the stream started.
    public func takeDetailedTrace() -> [String] {
        guard detailedDiagnostics else { return [] }
        defer { trace.removeAll(keepingCapacity: true) }
        return trace
    }

    /// Adds client-side geometry to the Advanced Profiling tape without doing
    /// interpolation work in an ordinary stream.
    func note(_ message: @autoclosure () -> String) {
        record(message())
    }

    /// The message is an autoclosure so a disabled trace costs no string. With
    /// Advanced Profiling off, which is the default, every host position packet
    /// was otherwise interpolating a line on the main actor and throwing it
    /// away. ``ColorTape/note(_:_:atNanoseconds:)`` does the same thing for the
    /// colour path.
    private func record(_ message: @autoclosure () -> String) {
        guard detailedDiagnostics else { return }
        if trace.count == 256 { trace.removeFirst(64) }
        trace.append(message())
    }

    /// The generation host telemetry has to carry to be about *this* client's
    /// ownership. Zero when there is none, which is the wire's own value for
    /// it: ``retainHostState(_:)`` reads a zero generation as "not from the
    /// generation now in force", and a host with no client ownership stamps
    /// its reports that way.
    ///
    /// Returning the last generation while owning nothing let every report
    /// from an abandoned one keep passing ``receiveHostPosition(_:)``'s guard,
    /// so a client that had already fallen back to ordinary input went on
    /// marking that host's cursor current. ``latestHostPosition`` is
    /// deliberately kept across a release for a keyboard restore; the *is
    /// current* flag beside it is what must not survive.
    private var currentGeneration: UInt32 {
        switch ownership {
        case .placingWindows(let generation), .windows(let generation): return generation
        case .macOS, .suppressed: return 0
        }
    }

    /// Tells both listeners that ownership moved. The owning controller first,
    /// so a client callback already sees the policy that matches the state it
    /// is being told about.
    private func announceOwnershipChange() {
        onOwnershipChange?()
        onTransition?(ownership)
    }

    private func normalized(_ value: CGFloat) -> UInt32 {
        UInt32(max(0, min(65_535, (value * 65_535).rounded())))
    }

    private var hostFlagsAllowNormalizedDesktopMotion: Bool {
        guard latestHostPositionIsCurrent,
              let flags = latestHostFlags else { return false }
        return flags & Self.normalizedMotionIncompatibleFlags == 0
    }

    private static let normalizedMotionIncompatibleFlags =
        CursorSyncFlags.cursorHidden
        | CursorSyncFlags.cursorClipped
        | CursorSyncFlags.handoffSuppressed
        | CursorSyncFlags.foregroundFullscreen
        | CursorSyncFlags.hostDisabled

    private func retainHostState(_ packet: CursorSyncPacket) {
        let usedNormalizedMotion = usesNormalizedDesktopMotion
        latestHostPosition = CGPoint(x: CGFloat(packet.x) / 65_535,
                                     y: CGFloat(packet.y) / 65_535)
        latestHostFlags = packet.flags
        latestHostPositionIsCurrent = packet.generation != 0
        if !usedNormalizedMotion, hostFlagsAllowNormalizedDesktopMotion {
            clientCursorPosition = latestHostPosition
        } else if usedNormalizedMotion, !hostFlagsAllowNormalizedDesktopMotion {
            clientCursorPosition = nil
        }
    }

    private func clampUnit(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1)
    }

}

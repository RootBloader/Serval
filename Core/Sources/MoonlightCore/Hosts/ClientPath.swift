import Foundation

/// This Mac's own network, and whether a host's silence means anything yet.
///
/// A Wi-Fi drop, a pulled dock and a Mac waking up all look like every PC
/// leaving at once: Bonjour withdraws what it had and every request fails. The
/// hosts are fine, and the network is usually back within seconds. Until
/// ``excusesSilence(at:)`` says otherwise, a miss changes no status and removes
/// no row. An answer always counts, so a Mac cabled straight to a PC, where
/// macOS may report no usable path, still works.
///
/// Time is passed in, so every rule can be tested.
public struct ClientPath: Sendable {
    public typealias Instant = ContinuousClock.Instant

    /// How long this Mac can be without a network before its hosts read as
    /// offline.
    public static let outageGrace = Duration.seconds(10)
    /// How long Wi-Fi gets to rejoin after the Mac wakes. The path can still
    /// read as it did before sleep for the first moments.
    public static let wakeGrace = Duration.seconds(5)
    /// How long the first report may take. It normally lands in milliseconds.
    public static let firstReportGrace = Duration.seconds(1)

    public enum Change: Equatable, Sendable {
        /// Nothing to act on. The first report of a usable path is one of
        /// these: it describes the path hosts are already being asked over.
        case none
        case lost
        /// The network is back after `outage`, or runs over other interfaces,
        /// where `outage` is zero.
        case changed(outage: Duration)
    }

    /// The interfaces of the last report, one name each.
    public private(set) var interfaces: [String] = []
    private var isUsable: Bool?
    private var lostAt: Instant?
    private var excusedUntil: Instant
    /// Kept apart, because the first report after a wake can be out of date.
    private var wakeExcusedUntil: Instant?

    public init(at now: Instant) {
        excusedUntil = now.advanced(by: Self.firstReportGrace)
    }

    /// Takes in what the system says about the path now.
    public mutating func report(isUsable: Bool, interfaces: [String], at now: Instant) -> Change {
        // The system lists an interface once per route through it.
        let unique = interfaces.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let previous = (isUsable: self.isUsable, interfaces: self.interfaces)
        self.isUsable = isUsable
        self.interfaces = unique
        guard isUsable else {
            guard previous.isUsable != false else { return .none }
            lostAt = now
            excusedUntil = now.advanced(by: Self.outageGrace)
            return .lost
        }
        if let lostAt {
            self.lostAt = nil
            excusedUntil = now
            wakeExcusedUntil = nil
            return .changed(outage: lostAt.duration(to: now))
        }
        guard previous.isUsable != nil else {
            excusedUntil = now
            return .none
        }
        return previous.interfaces == unique ? .none : .changed(outage: .zero)
    }

    /// The Mac woke up at `instant`.
    public mutating func woke(at instant: Instant) {
        wakeExcusedUntil = instant.advanced(by: Self.wakeGrace)
    }

    /// Whether a host that doesn't answer now may only look silent from here.
    public func excusesSilence(at now: Instant) -> Bool {
        now < excusedUntil || wakeExcusedUntil.map { now < $0 } ?? false
    }
}

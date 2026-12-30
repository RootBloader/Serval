import Foundation

/// The clock the connecting backdrop moves by. It runs at real time, & each
/// connection step makes it run faster for about a second.
///
/// The time shown is the exact integral of the rate, so the picture speeds up &
/// slows down without a jump, at any refresh rate.
public struct BackdropClock: Sendable {
    /// What one step adds to the rate, & the most that steps can add together.
    /// A fast connect reports ten steps in a third of a second.
    private static let stepBoost: Float = 1.6
    private static let mostBoost: Float = 3
    private static let rise: Float = 0.07
    private static let fall: Float = 0.6
    /// The height of `exp(-t / fall) - exp(-t / rise)` at its peak, 0.17 s in.
    private static let peak: Float = 0.665

    /// One per connection step, so a connect holds a few dozen at most.
    private var boosts: [(start: Float, amount: Float)] = []

    public init() {}

    /// Records that a connection step changed `now` seconds in.
    public mutating func step(at now: Float) {
        let load = boosts.reduce(0) { $0 + $1.amount * exp(-(now - $1.start) / Self.fall) }
        let amount = Self.stepBoost * max(1 - load / Self.mostBoost, 0)
        if amount > 0.01 { boosts.append((now, amount)) }
    }

    /// The backdrop's time after `now` real seconds.
    public func time(at now: Float) -> Float {
        boosts.reduce(now) { time, boost in
            let t = max(now - boost.start, 0)
            return time + boost.amount / Self.peak
                * (Self.fall * (1 - exp(-t / Self.fall)) - Self.rise * (1 - exp(-t / Self.rise)))
        }
    }
}

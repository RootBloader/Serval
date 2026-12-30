import Testing
@testable import MoonlightCore

@Suite struct BackdropClockTests {
    /// Backdrop seconds per real second around `now`.
    private static func rate(_ clock: BackdropClock, at now: Float) -> Float {
        (clock.time(at: now + 0.005) - clock.time(at: now - 0.005)) / 0.01
    }

    @Test func itKeepsRealTimeUntilAStep() {
        #expect(BackdropClock().time(at: 7.5) == 7.5)
    }

    @Test func aStepSpeedsItUpThenFades() {
        var clock = BackdropClock()
        clock.step(at: 2)
        #expect(abs(Self.rate(clock, at: 1.9) - 1) < 0.01)
        #expect(abs(Self.rate(clock, at: 2.17) - 2.6) < 0.03)
        #expect(Self.rate(clock, at: 3) < 1.6)
        #expect(Self.rate(clock, at: 5) < 1.03)
    }

    @Test func stepsMillisecondsApartDoNotAddUp() {
        var clock = BackdropClock()
        for index in 0 ..< 12 { clock.step(at: 1 + Float(index) * 0.005) }
        let fastest = stride(from: Float(1), through: 4, by: 1.0 / 60)
            .map { Self.rate(clock, at: $0) }.max()!
        #expect(fastest > 3 && fastest < 5.6)
    }

    @Test func aStepNeverMovesTheTimeItself() {
        var clock = BackdropClock()
        for step: Float in [0.1, 1.1, 1.2, 9, 20, 40] {
            let before = clock.time(at: step)
            clock.step(at: step)
            #expect(clock.time(at: step) == before)
        }
    }
}

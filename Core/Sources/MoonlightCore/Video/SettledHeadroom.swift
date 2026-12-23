/// Waits for a display's HDR headroom to stop moving.
///
/// At rest macOS keeps it low, 1.2 on a display that goes to 3.6. With HDR on
/// screen a third-party display reaches its full headroom within a frame, and a
/// built-in one climbs for about two seconds. How far it goes depends on the
/// brightness setting.
public struct SettledHeadroom: Sendable, Equatable {
    /// How many readings in a row have to agree, taken a second apart.
    static let agreeingReadings = 3

    /// Readings up to this don't say anything about the display. It rests at 1.2
    /// at every brightness, and stays there while the window with the HDR is
    /// covered. A built-in one can read 1.21 for the first 100 ms of its climb.
    /// The lowest place one stops is 1.25, at full brightness.
    static let highestResting = 1.24

    private var held = 0.0
    private var readings = 0

    public init() {}

    /// Returns the headroom once it has held within 1%, and nil until then.
    public mutating func note(_ headroom: Double) -> Double? {
        guard headroom.isFinite, headroom > Self.highestResting else {
            self = SettledHeadroom()
            return nil
        }
        if readings > 0, abs(headroom / held - 1) <= 0.01 {
            readings += 1
        } else {
            held = headroom
            readings = 1
        }
        return readings >= Self.agreeingReadings ? held : nil
    }

    /// The headroom to plan a stream with, from readings taken 50 ms apart once
    /// HDR is on screen, or nil while the last three don't agree within 0.5%. A
    /// display that's still climbing moves by 2% or more in that time.
    public static func atLaunch(_ readings: [Double]) -> Double? {
        let last = readings.suffix(3)
        guard last.count == 3, let low = last.min(), let high = last.max(),
              low > highestResting, high / low < 1.005 else { return nil }
        return last.last
    }
}

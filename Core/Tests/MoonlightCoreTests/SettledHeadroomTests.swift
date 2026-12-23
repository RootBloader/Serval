import Testing
@testable import MoonlightCore

@Suite struct SettledHeadroomTests {
    /// Readings from a display that opens at 1.2 and settles at 3.6. The first
    /// one would have reported a 244-nit peak for a 729-nit display.
    @Test func theRampWhenHDRStartsIsNotReported() {
        var headroom = SettledHeadroom()
        let reported = [1.2, 2.1, 3.3, 3.59, 3.59].map { headroom.note($0) }
        #expect(reported == [nil, nil, nil, nil, nil])
        #expect(headroom.note(3.59) == 3.59)
        #expect(VideoToolboxRenderer.exactPeakNits(headroom: 3.59) == 729)
        #expect(VideoToolboxRenderer.exactPeakNits(headroom: 1.2) == 244)
    }

    @Test func aBrightnessChangeSettlesAgain() {
        var headroom = SettledHeadroom()
        for _ in 0..<3 { _ = headroom.note(3.59) }
        #expect(headroom.note(2.0) == nil)
        #expect(headroom.note(2.0) == nil)
        #expect(headroom.note(2.0) == 2.0)
    }

    /// A third-party display is there by the first reading, or a few later on a
    /// busy Mac.
    @Test func aSettledDisplayIsReportedAtLaunch() {
        #expect(SettledHeadroom.atLaunch([3.59, 3.59]) == nil)
        #expect(SettledHeadroom.atLaunch([3.59, 3.59, 3.59]) == 3.59)
        #expect(SettledHeadroom.atLaunch([1.2, 1.2, 1.2, 3.59, 3.59]) == nil)
        #expect(SettledHeadroom.atLaunch([1.2, 1.2, 1.2, 3.59, 3.59, 3.59]) == 3.59)
        #expect(SettledHeadroom.atLaunch([1.25, 1.25, 1.25]) == 1.25)
    }

    /// Measured on a built-in display on its way to 2.0.
    @Test func aClimbingDisplayIsNotReportedAtLaunch() {
        let climb = [1.205, 1.21, 1.226, 1.24, 1.257, 1.272, 1.29, 1.305]
        for count in 1...climb.count {
            #expect(SettledHeadroom.atLaunch(Array(climb.prefix(count))) == nil)
        }
    }

    /// A covered window leaves the display at rest, and a built-in one can hold
    /// 1.21 before it climbs. Taken as a peak, 1.2 is 244 nits.
    @Test(arguments: [1.2, 1.21])
    func aRestingDisplayIsNeverReported(reading: Double) {
        #expect(SettledHeadroom.atLaunch(Array(repeating: reading, count: 8)) == nil)
        var headroom = SettledHeadroom()
        for _ in 0..<5 { #expect(headroom.note(reading) == nil) }
    }

    /// 1 is what macOS reports with no HDR on screen, so it's never a peak.
    @Test(arguments: [1.0, 0, .nan, .infinity])
    func aReadingWithoutHDRStartsOver(reading: Double) {
        var headroom = SettledHeadroom()
        for _ in 0..<2 { _ = headroom.note(3.59) }
        #expect(headroom.note(reading) == nil)
        #expect(headroom.note(3.59) == nil)
    }
}

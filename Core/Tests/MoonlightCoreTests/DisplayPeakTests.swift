import Testing
@testable import MoonlightCore

@Suite struct DisplayPeakTests {
    private static let monitor = DisplayPeak.Identity(vendor: 1234, product: 5678, serial: 1001)

    /// A `DisplayAttributes` dictionary shaped like the registry's, for a
    /// monitor whose `Luminance.Max` is in 16.16 fixed point.
    private static func attributes(vendor: Int = 1234, product: Int = 5678, serial: Int? = 1001,
                                   max: Any? = 65_109_115) -> [String: Any] {
        var productAttributes: [String: Any] = [
            "ManufacturerID": "EXM", "LegacyManufacturerID": vendor,
            "ProductID": product, "ProductName": "Example"
        ]
        productAttributes["SerialNumber"] = serial
        var attributes: [String: Any] = ["ProductAttributes": productAttributes, "SupportsPQEOTF": true]
        if let max {
            attributes["Luminance"] = ["Max": max, "MaxFrameAverage": 18_139_184, "Min": 39]
        }
        return attributes
    }

    /// The built-in panel's entry: no `Luminance`, & a `ProductID` too large
    /// for the 32-bit model number Core Graphics gives.
    private static var builtInAttributes: [String: Any] {
        ["ProductAttributes": ["ManufacturerID": "00-10-fa", "LegacyManufacturerID": 1552,
                               "ProductID": 1 << 40]]
    }

    /// 525 nits for the product, beside a panel figure on another scale.
    private static var calibration: [String: Any] {
        ["lMinProduct": 2 * 65536, "lMaxProduct": 525 * 65536, "lMaxPanel": 2000 * 65536]
    }

    @Test func fixedPointIsSixteenBitsOfFraction() {
        #expect(DisplayPeak.nits(fixedPoint: 65_109_115) == 993)
        #expect(DisplayPeak.nits(fixedPoint: 525 * 65536) == 525)
        #expect(DisplayPeak.nits(fixedPoint: 1000 * 65536) == 1000)
    }

    /// 80 & 10,000 nits are the ends of the range, both included.
    @Test func theEndsOfTheRangeArePeaks() {
        #expect(DisplayPeak.nits(fixedPoint: 80 * 65536) == 80)
        #expect(DisplayPeak.nits(fixedPoint: 10_000 * 65536) == 10_000)
    }

    /// 39 is the `Luminance.Min` of the monitor above read as a peak, & 993 is
    /// its peak stored without the fixed-point shift.
    @Test(arguments: [0, 39, 993, 80 * 65536 - 1, 10_000 * 65536 + 1, -65_109_115])
    func anImplausibleNumberIsNoPeak(raw: Int) {
        #expect(DisplayPeak.nits(fixedPoint: raw) == nil)
    }

    @Test func somethingThatIsNotANumberIsNoPeak() {
        #expect(DisplayPeak.nits(fixedPoint: nil) == nil)
        #expect(DisplayPeak.nits(fixedPoint: "65109115") == nil)
        #expect(DisplayPeak.nits(fixedPoint: ["Max": 65_109_115]) == nil)
        #expect(DisplayPeak.nits(fixedPoint: Double.nan) == nil)
    }

    @Test func aMonitorIsMatchedByVendorProductAndSerial() {
        let entries = [Self.builtInAttributes, Self.attributes()]
        #expect(DisplayPeak.monitorPeak(for: Self.monitor, displayAttributes: entries) == 993)
    }

    @Test(arguments: [
        DisplayPeak.Identity(vendor: 1235, product: 5678, serial: 1001),
        DisplayPeak.Identity(vendor: 1234, product: 5679, serial: 1001)
    ])
    func anotherVendorOrProductIsNoMatch(identity: DisplayPeak.Identity) {
        #expect(DisplayPeak.monitorPeak(for: identity, displayAttributes: [Self.attributes()]) == nil)
    }

    /// Two monitors of one model, a 1000-nit revision & a 600-nit one.
    @Test func theSerialPicksBetweenTwoOfTheSameModel() {
        let entries = [Self.attributes(serial: 1001, max: 1000 * 65536),
                       Self.attributes(serial: 1002, max: 600 * 65536)]
        #expect(DisplayPeak.monitorPeak(for: Self.monitor, displayAttributes: entries) == 1000)
        let second = DisplayPeak.Identity(vendor: 1234, product: 5678, serial: 1002)
        #expect(DisplayPeak.monitorPeak(for: second, displayAttributes: entries) == 600)
    }

    @Test func anUnmatchedSerialTakesTheModelWhenItsEntriesAgree() {
        let stranger = DisplayPeak.Identity(vendor: 1234, product: 5678, serial: 7)
        let agreeing = [Self.attributes(serial: 1001), Self.attributes(serial: 1002)]
        #expect(DisplayPeak.monitorPeak(for: stranger, displayAttributes: agreeing) == 993)
        let differing = [Self.attributes(serial: 1001), Self.attributes(serial: 1002, max: 600 * 65536)]
        #expect(DisplayPeak.monitorPeak(for: stranger, displayAttributes: differing) == nil)
    }

    /// Core Graphics gives serial 0 for a monitor whose EDID has none, & the
    /// registry entry then has no `SerialNumber` key.
    @Test func aMonitorWithoutASerialMatchesAnEntryWithoutOne() {
        let unserialed = DisplayPeak.Identity(vendor: 1234, product: 5678, serial: 0)
        let entries = [Self.attributes(serial: nil, max: 1000 * 65536),
                       Self.attributes(serial: 1002, max: 600 * 65536)]
        #expect(DisplayPeak.monitorPeak(for: unserialed, displayAttributes: entries) == 1000)
    }

    @Test func aMonitorThatReportsNoUsableLuminanceHasNoPeak() {
        for max in [nil, 0, 39, "993"] as [Any?] {
            #expect(DisplayPeak.monitorPeak(for: Self.monitor,
                                            displayAttributes: [Self.attributes(max: max)]) == nil)
        }
        #expect(DisplayPeak.monitorPeak(for: Self.monitor, displayAttributes: []) == nil)
        #expect(DisplayPeak.monitorPeak(for: Self.monitor, displayAttributes: [["PortID": 1]]) == nil)
    }

    @Test func theBuiltInPanelReadsItsBacklightCalibration() {
        #expect(DisplayPeak.builtInPeak(calibrations: [Self.calibration], potentialHeadroom: 2.0) == 525)
        #expect(DisplayPeak.builtInPeak(calibrations: [], potentialHeadroom: 2.0) == nil)
        #expect(DisplayPeak.builtInPeak(calibrations: [["lMaxPanel": 2000 * 65536]],
                                        potentialHeadroom: 2.0) == nil)
        #expect(DisplayPeak.builtInPeak(calibrations: [["lMaxProduct": 0]], potentialHeadroom: 2.0) == nil)
    }

    @Test func twoBacklightsThatDisagreeGiveNoPeak() {
        let other: [String: Any] = ["lMaxProduct": 400 * 65536]
        #expect(DisplayPeak.builtInPeak(calibrations: [Self.calibration, other],
                                        potentialHeadroom: 2.0) == nil)
        #expect(DisplayPeak.builtInPeak(calibrations: [Self.calibration, Self.calibration],
                                        potentialHeadroom: 2.0) == 525)
    }

    /// 16 is the potential headroom of a built-in panel that shows HDR above
    /// its SDR maximum.
    @Test(arguments: [2.2, 16.0])
    func aBuiltInPanelWithMoreHeadroomThanWasCheckedGivesNoPeak(potential: Double) {
        #expect(DisplayPeak.builtInPeak(calibrations: [Self.calibration], potentialHeadroom: potential) == nil)
    }

    @Test func aBuiltInPanelNeverTakesAMonitorsReport() {
        // The built-in panel's vendor & a model number that happens to match
        // a monitor entry: the backlight still decides.
        let entries = [Self.attributes(vendor: 1552, product: 4321, serial: 0, max: 1000 * 65536)]
        let builtIn = DisplayPeak.Identity(vendor: 1552, product: 4321, serial: 0)
        #expect(DisplayPeak.resolve(isBuiltIn: true, identity: builtIn, potentialHeadroom: 2.0,
                                    displayAttributes: entries, backlightCalibrations: [Self.calibration])
                == DisplayPeak(nits: 525, source: .builtInCalibration))
        #expect(DisplayPeak.resolve(isBuiltIn: true, identity: builtIn, potentialHeadroom: 2.0,
                                    displayAttributes: entries, backlightCalibrations: []) == nil)
    }

    @Test func anExternalMonitorNeverTakesTheBacklightCalibration() {
        #expect(DisplayPeak.resolve(isBuiltIn: false, identity: Self.monitor, potentialHeadroom: 9.93,
                                    displayAttributes: [Self.builtInAttributes, Self.attributes()],
                                    backlightCalibrations: [Self.calibration])
                == DisplayPeak(nits: 993, source: .monitorReport))
        #expect(DisplayPeak.resolve(isBuiltIn: false, identity: Self.monitor, potentialHeadroom: 9.93,
                                    displayAttributes: [Self.builtInAttributes],
                                    backlightCalibrations: [Self.calibration]) == nil)
    }
}

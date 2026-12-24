import Foundation
import Testing
@testable import MoonlightCore

@Suite struct DisplayWhiteTests {
    private static let vendor: UInt32 = 1234

    /// A built-in panel's framebuffer as the registry shapes it: not marked
    /// external, no `Luminance`, a 64-bit `ProductID`, & its SDR white in
    /// 16.16 fixed point.
    private static func panel(level: Any? = 15_487_252, vendor: Int = 1234) -> [String: Any] {
        var framebuffer: [String: Any] = [
            "DisplayAttributes": ["ProductAttributes": ["ManufacturerID": "00-00-01",
                                                        "LegacyManufacturerID": vendor,
                                                        "ProductID": 1 << 40]]
        ]
        framebuffer["IOMFBBrightnessLevel"] = level
        return framebuffer
    }

    /// A monitor's framebuffer: marked external, with a level that holds its
    /// `Luminance.MaxFrameAverage`.
    private static func monitor(vendor: Int = 5678) -> [String: Any] {
        ["external": true,
         "IOMFBBrightnessLevel": 18_139_184,
         "DisplayAttributes": [
            "ProductAttributes": ["ManufacturerID": "EXM", "LegacyManufacturerID": vendor,
                                  "ProductID": 4321, "SerialNumber": 1001, "ProductName": "Example"],
            "Luminance": ["Max": 65_109_115, "MaxFrameAverage": 18_139_184, "Min": 39]
         ]]
    }

    private static func resolve(override: Int? = nil, isBuiltIn: Bool = true,
                                framebuffers: [[String: Any]]) -> DisplayWhite {
        DisplayWhite.resolve(override: override, isBuiltIn: isBuiltIn, vendor: vendor,
                             framebuffers: framebuffers)
    }

    // MARK: Decoding

    /// The three levels are one 500-nit panel's at a 35%, 67% & 100% slider.
    @Test func fixedPointIsSixteenBitsOfFraction() throws {
        #expect(try #require(DisplayWhite.whiteNits(fixedPoint: 2_565_466)).rounded() == 39)
        #expect(try #require(DisplayWhite.whiteNits(fixedPoint: 15_487_252)).rounded() == 236)
        #expect(try #require(DisplayWhite.whiteNits(fixedPoint: 33_030_272)).rounded() == 504)
        #expect(DisplayWhite.whiteNits(fixedPoint: 300 * 65536 + 32768) == 300.5)
    }

    /// 2 & 2000 nits are the ends of the range, both included.
    @Test func theEndsOfTheRangeAreWhites() {
        #expect(DisplayWhite.whiteNits(fixedPoint: 2 * 65536) == 2)
        #expect(DisplayWhite.whiteNits(fixedPoint: 2000 * 65536) == 2000)
    }

    /// 236 is a white stored without the fixed-point shift.
    @Test(arguments: [0, 236, 2 * 65536 - 1, 2000 * 65536 + 1, -15_487_252])
    func anImplausibleNumberIsNoWhite(raw: Int) {
        #expect(DisplayWhite.whiteNits(fixedPoint: raw) == nil)
    }

    /// An unset level in the registry holds 2^64 - 1.
    @Test func anUnsetLevelIsNoWhite() {
        #expect(DisplayWhite.whiteNits(fixedPoint: NSNumber(value: UInt64.max)) == nil)
        #expect(Self.resolve(framebuffers: [Self.panel(level: NSNumber(value: UInt64.max))])
            == DisplayWhite(nits: 203, source: .builtInUnread))
    }

    @Test func somethingThatIsNotANumberIsNoWhite() {
        #expect(DisplayWhite.whiteNits(fixedPoint: nil) == nil)
        #expect(DisplayWhite.whiteNits(fixedPoint: "15487252") == nil)
        #expect(DisplayWhite.whiteNits(fixedPoint: ["Max": 15_487_252]) == nil)
        #expect(DisplayWhite.whiteNits(fixedPoint: Double.nan) == nil)
    }

    // MARK: The level

    /// Under 203 nits the video layer already puts 203 on white.
    @Test(arguments: [2.0, 39.15, 150, 203, 203.4])
    func aPanelAtOrUnderTheReferenceGetsTheReference(white: Double) {
        #expect(DisplayWhite.level(builtInWhiteNits: white) == 203)
    }

    @Test func aBrighterPanelGetsItsOwnWhiteRounded() {
        #expect(DisplayWhite.level(builtInWhiteNits: 203.5) == 204)
        #expect(DisplayWhite.level(builtInWhiteNits: 236.3) == 236)
        #expect(DisplayWhite.level(builtInWhiteNits: 393.47) == 393)
        #expect(DisplayWhite.level(builtInWhiteNits: 479.5) == 480)
    }

    /// Windows takes no more than 480.
    @Test(arguments: [480.6, 504, 1600, 2000])
    func aPanelOverTheHostsRangeGetsItsTop(white: Double) {
        #expect(DisplayWhite.level(builtInWhiteNits: white) == 480)
    }

    @Test func theHostRangeIsEightyToFourHundredEighty() {
        #expect(DisplayWhite.hostRange == 80...480)
    }

    // MARK: Finding the built-in panel

    @Test func theBuiltInPanelIsReadPastAMonitor() {
        let white = DisplayWhite.builtInWhiteNits(vendor: Self.vendor,
                                                  framebuffers: [Self.monitor(), Self.panel()])
        #expect(white?.rounded() == 236)
    }

    /// An external display from the built-in panel's vendor still isn't the
    /// panel.
    @Test func anExternalFramebufferIsNeverThePanel() {
        #expect(DisplayWhite.builtInWhiteNits(
            vendor: Self.vendor, framebuffers: [Self.monitor(vendor: 1234)]) == nil)
    }

    /// A framebuffer with nothing attached has no `ProductAttributes`.
    @Test func aFramebufferWithoutTheVendorIsSkipped() {
        let bare: [String: Any] = ["IOMFBBrightnessLevel": 300 * 65536]
        let emptyAttributes: [String: Any] = ["IOMFBBrightnessLevel": 300 * 65536,
                                              "DisplayAttributes": [String: Any]()]
        #expect(DisplayWhite.builtInWhiteNits(
            vendor: Self.vendor, framebuffers: [bare, emptyAttributes, Self.panel(vendor: 999)]) == nil)
        #expect(DisplayWhite.builtInWhiteNits(
            vendor: Self.vendor,
            framebuffers: [bare, emptyAttributes, Self.panel(level: 300 * 65536)]) == 300)
    }

    @Test func twoPanelsThatDisagreeGiveNothing() {
        let framebuffers = [Self.panel(level: 100 * 65536), Self.panel(level: 300 * 65536)]
        #expect(DisplayWhite.builtInWhiteNits(vendor: Self.vendor, framebuffers: framebuffers) == nil)
        #expect(DisplayWhite.builtInWhiteNits(
            vendor: Self.vendor, framebuffers: [Self.panel(), Self.panel()])?.rounded() == 236)
    }

    @Test func anEmptyRegistryGivesNothing() {
        #expect(DisplayWhite.builtInWhiteNits(vendor: Self.vendor, framebuffers: []) == nil)
    }

    // MARK: Resolving

    @Test func aBuiltInPanelFollowsItsWhite() {
        #expect(Self.resolve(framebuffers: [Self.monitor(), Self.panel(level: 2_565_466)])
            == DisplayWhite(nits: 203, source: .builtInPanel(whiteNits: 39)))
        #expect(Self.resolve(framebuffers: [Self.monitor(), Self.panel()])
            == DisplayWhite(nits: 236, source: .builtInPanel(whiteNits: 236)))
        #expect(Self.resolve(framebuffers: [Self.monitor(), Self.panel(level: 33_030_272)])
            == DisplayWhite(nits: 480, source: .builtInPanel(whiteNits: 504)))
    }

    /// Whatever the registry holds for the built-in panel beside it.
    @Test(arguments: [2_565_466, 15_487_252, 33_030_272])
    func anExternalDisplayAlwaysGetsTheReference(level: Int) {
        #expect(Self.resolve(isBuiltIn: false, framebuffers: [Self.monitor(), Self.panel(level: level)])
            == DisplayWhite(nits: 203, source: .monitor))
    }

    @Test(arguments: [nil, 0, 236, 2001 * 65536] as [Int?])
    func aBuiltInPanelWithNoPlausibleWhiteGetsTheReference(level: Int?) {
        #expect(Self.resolve(framebuffers: [Self.monitor(), Self.panel(level: level)])
            == DisplayWhite(nits: 203, source: .builtInUnread))
    }

    @Test func aBuiltInPanelMissingFromTheRegistryGetsTheReference() {
        #expect(Self.resolve(framebuffers: []) == DisplayWhite(nits: 203, source: .builtInUnread))
        #expect(Self.resolve(framebuffers: [Self.monitor()])
            == DisplayWhite(nits: 203, source: .builtInUnread))
    }

    @Test(arguments: [true, false])
    func theOverrideWinsOnEveryDisplay(isBuiltIn: Bool) {
        #expect(Self.resolve(override: 200, isBuiltIn: isBuiltIn,
                             framebuffers: [Self.monitor(), Self.panel(level: 33_030_272)])
            == DisplayWhite(nits: 200, source: .override))
    }

    /// No display to ask about counts as not built in.
    @Test func readingWithoutADisplayGivesTheReferenceOrTheOverride() {
        #expect(DisplayWhite.read(display: nil, override: nil) == DisplayWhite(nits: 203, source: .monitor))
        #expect(DisplayWhite.read(display: 0, override: nil) == DisplayWhite(nits: 203, source: .monitor))
        #expect(DisplayWhite.read(display: nil, override: 320) == DisplayWhite(nits: 320, source: .override))
    }

    // MARK: The log line

    @Test func theLogLineNamesTheLevelAndItsOrigin() {
        #expect(DisplayWhite(nits: 203, source: .monitor).logLine
            == "SDR white 203 nits, fixed for a display that isn't built in, asking the host to set it")
        #expect(DisplayWhite(nits: 480, source: .builtInPanel(whiteNits: 504)).logLine
            == "SDR white 480 nits, from the built-in panel's white of 504 nits, asking the host to set it")
        #expect(DisplayWhite(nits: 203, source: .builtInUnread).logLine
            == "SDR white 203 nits, fixed because the built-in panel's white couldn't be read, "
            + "asking the host to set it")
        #expect(DisplayWhite(nits: 200, source: .override).logLine
            == "SDR white 200 nits, from the stream.hdrReferenceWhiteNits override, asking the host to set it")
    }
}

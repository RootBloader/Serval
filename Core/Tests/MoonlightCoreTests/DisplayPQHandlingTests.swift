import Foundation
import Testing
@testable import MoonlightCore

/// Which displays Caracal Color may name an SDR white level for.
///
/// The cost of getting this wrong is asymmetric, which is why it is tested
/// rather than inlined at the call site. Classifying a normalised display as
/// absolute means the streamed desktop keeps whatever white the host happened
/// to be set to, which is the status quo. Classifying an absolute display as
/// normalised means sending a constant that cannot be right at any brightness,
/// so the streamed desktop is visibly wrong and the setting looks broken.
@Suite struct DisplayPQHandlingTests {
    /// Dell's vendor ID. CTA-861 packs three letters into five bits each: D=4,
    /// E=5, L=12 -> (4<<10)|(5<<5)|12 = 0x10AC.
    private static let dell: UInt32 = 0x10AC
    private static let apple: UInt32 = 0x610

    /// The case the whole feature is for. Measured: 200 nits lands streamed
    /// white on SDR white here and stays there across the brightness range.
    @Test func aThirdPartyExternalDisplayIsNormalised() {
        #expect(DisplayPQHandling.forDisplay(isBuiltin: false, vendorID: Self.dell)
                == .normalised)
    }

    /// macOS drives the built-in panel's absolute luminance, so the matching
    /// level is its own SDR white and moves with brightness. Nothing to send.
    @Test func theBuiltInPanelIsAbsolute() {
        #expect(DisplayPQHandling.forDisplay(isBuiltin: true, vendorID: Self.apple)
                == .absolute)
    }

    /// The reason the rule is not simply `!isBuiltin`. A Studio Display or Pro
    /// Display XDR is external and still one macOS drives directly, so vendor
    /// decides. Guarding this is the whole point of carrying the vendor at all.
    @Test func anExternalAppleDisplayIsAbsolute() {
        #expect(DisplayPQHandling.forDisplay(isBuiltin: false, vendorID: Self.apple)
                == .absolute)
    }

    /// A built-in that somehow reports a non-Apple vendor is still a built-in.
    /// Either half being true is enough to stay out of the way.
    @Test func builtInWinsOverAnUnexpectedVendor() {
        #expect(DisplayPQHandling.forDisplay(isBuiltin: true, vendorID: Self.dell)
                == .absolute)
    }
}

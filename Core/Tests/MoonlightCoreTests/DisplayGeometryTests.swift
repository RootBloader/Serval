import CoreGraphics
import Testing
@testable import MoonlightCore

/// Following the display means the monitor's own size. These pin the two limits
/// that decide it, the panel's pixel grid and the framebuffer the compositor
/// draws, and the even-rounding that keeps chroma planes whole.
@Suite struct DisplayGeometryTests {
    /// The modes a MacBook Air 13" reports while running the scaled "looks like
    /// 1470x956" mode, read from `CGDisplayCopyAllDisplayModes`. The panel is
    /// 2560x1664 and the four largest modes all draw more than that.
    private static let macBookAirModes = [
        DisplayGeometry.DisplayMode(pointWidth: 1710, pointHeight: 1112,
                                    pixelWidth: 3420, pixelHeight: 2224, isNative: false),
        DisplayGeometry.DisplayMode(pointWidth: 1710, pointHeight: 1068,
                                    pixelWidth: 3420, pixelHeight: 2136, isNative: false),
        DisplayGeometry.DisplayMode(pointWidth: 1470, pointHeight: 956,
                                    pixelWidth: 2940, pixelHeight: 1912, isNative: false),
        DisplayGeometry.DisplayMode(pointWidth: 1470, pointHeight: 918,
                                    pixelWidth: 2940, pixelHeight: 1836, isNative: false),
        DisplayGeometry.DisplayMode(pointWidth: 1280, pointHeight: 832,
                                    pixelWidth: 2560, pixelHeight: 1664, isNative: true),
        DisplayGeometry.DisplayMode(pointWidth: 2560, pointHeight: 1664,
                                    pixelWidth: 2560, pixelHeight: 1664, isNative: true),
        DisplayGeometry.DisplayMode(pointWidth: 2560, pointHeight: 1600,
                                    pixelWidth: 2560, pixelHeight: 1600, isNative: false),
        DisplayGeometry.DisplayMode(pointWidth: 1024, pointHeight: 666,
                                    pixelWidth: 2048, pixelHeight: 1332, isNative: false)
    ]

    @Test func evenFloorRoundsDownToEven() {
        #expect(DisplayGeometry.evenFloor(1440) == 1440)
        #expect(DisplayGeometry.evenFloor(1441) == 1440)
        #expect(DisplayGeometry.evenFloor(1439) == 1438)
        #expect(DisplayGeometry.evenFloor(1439.9) == 1438)
    }

    /// Chroma needs a whole sample in each axis, so nothing odd may escape, and
    /// a size too small to carry one is floored to the smallest legal frame
    /// rather than to zero.
    @Test func evenFloorNeverGoesBelowTwo() {
        #expect(DisplayGeometry.evenFloor(1) == 2)
        #expect(DisplayGeometry.evenFloor(0) == 2)
        #expect(DisplayGeometry.evenFloor(-40) == 2)
        #expect(DisplayGeometry.evenFloor(.nan) == 2)
        #expect(DisplayGeometry.evenFloor(2) == 2)
    }

    /// The framebuffer is the point size times the backing scale: a 3440x1440
    /// panel at 2x draws 6880x2880.
    @Test func backingPixelsScaleThePointSize() {
        let size = DisplayGeometry.backingPixels(
            pointSize: CGSize(width: 3440, height: 1440), scale: 2)
        #expect(size == DisplayGeometry.Resolution(width: 6880, height: 2880))
    }

    /// A 1x panel returns its point size unchanged.
    @Test func backingPixelsOnAOneToOnePanelAreThePointSize() {
        let size = DisplayGeometry.backingPixels(
            pointSize: CGSize(width: 3440, height: 1440), scale: 1)
        #expect(size == DisplayGeometry.Resolution(width: 3440, height: 1440))
    }

    /// The native flag beats size. Four of this Mac's modes draw more pixels than
    /// the two flagged ones, and every one of those four is the GPU rendering
    /// large and resampling down onto the same 2560x1664 panel.
    @Test func panelPixelsPrefersTheNativeFlagOverTheLargestMode() {
        #expect(DisplayGeometry.panelPixels(from: Self.macBookAirModes)
            == DisplayGeometry.Resolution(width: 2560, height: 1664))
    }

    /// With nothing flagged, which is what a virtual or DisplayLink display can
    /// report, the largest unscaled mode is the panel. Here that is 2560x1664
    /// again, and not the 2940x1912 the display is currently drawing.
    @Test func panelPixelsFallsBackToTheLargestUnscaledMode() {
        let unflagged = Self.macBookAirModes.map {
            DisplayGeometry.DisplayMode(pointWidth: $0.pointWidth, pointHeight: $0.pointHeight,
                                        pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight,
                                        isNative: false)
        }
        #expect(DisplayGeometry.panelPixels(from: unflagged)
            == DisplayGeometry.Resolution(width: 2560, height: 1664))
    }

    /// With no flag and no 1x mode either, the largest mode of any kind is all
    /// there is to go on. It can overshoot the panel, which is what
    /// `matchedPixels` then caps.
    @Test func panelPixelsFallsBackToTheLargestModeOfAnyKind() {
        let scaledOnly = [
            DisplayGeometry.DisplayMode(pointWidth: 1470, pointHeight: 956,
                                        pixelWidth: 2940, pixelHeight: 1912, isNative: false),
            DisplayGeometry.DisplayMode(pointWidth: 1280, pointHeight: 832,
                                        pixelWidth: 2560, pixelHeight: 1664, isNative: false)
        ]
        #expect(DisplayGeometry.panelPixels(from: scaledOnly)
            == DisplayGeometry.Resolution(width: 2940, height: 1912))
    }

    /// No modes at all is not a size to guess at.
    @Test func panelPixelsIsNilWithoutModes() {
        #expect(DisplayGeometry.panelPixels(from: []) == nil)
    }

    /// The scaled Retina case, and the reason this rule exists. The framebuffer
    /// is 2940x1912 and the panel is 2560x1664, so the stream asks for the panel:
    /// the 15% the GPU is drawing beyond it is thrown away by the display's own
    /// scaler before any of it reaches a pixel.
    @Test func matchedPixelsCapAtThePanelWhenTheFramebufferIsLarger() {
        let matched = DisplayGeometry.matchedPixels(
            panelPixels: DisplayGeometry.Resolution(width: 2560, height: 1664),
            backingPixels: DisplayGeometry.Resolution(width: 2940, height: 1912))
        #expect(matched == DisplayGeometry.Resolution(width: 2560, height: 1664))
    }

    /// The other direction: a 4K panel driven at 1080p. The panel has the pixels
    /// but macOS is not drawing them, so anything above 1920x1080 dies in the
    /// compositor.
    @Test func matchedPixelsCapAtTheFramebufferWhenThePanelIsLarger() {
        let matched = DisplayGeometry.matchedPixels(
            panelPixels: DisplayGeometry.Resolution(width: 3840, height: 2160),
            backingPixels: DisplayGeometry.Resolution(width: 1920, height: 1080))
        #expect(matched == DisplayGeometry.Resolution(width: 1920, height: 1080))
    }

    /// A display whose modes said nothing usable leaves the framebuffer as the
    /// only limit there is.
    @Test func matchedPixelsUseTheFramebufferWithoutAPanelSize() {
        let matched = DisplayGeometry.matchedPixels(
            panelPixels: nil,
            backingPixels: DisplayGeometry.Resolution(width: 3440, height: 1440))
        #expect(matched == DisplayGeometry.Resolution(width: 3440, height: 1440))
    }

    /// The winner is used whole. Mixing the narrower width with the shorter
    /// height would produce 1920x1080 here, an aspect ratio neither screen
    /// measurement has, and the window locks its shape to whatever this returns.
    @Test func matchedPixelsNeverMixAxesFromDifferentCandidates() {
        let matched = DisplayGeometry.matchedPixels(
            panelPixels: DisplayGeometry.Resolution(width: 3840, height: 1080),
            backingPixels: DisplayGeometry.Resolution(width: 1920, height: 2160))
        #expect(matched == DisplayGeometry.Resolution(width: 3840, height: 1080))
    }

    /// Whatever wins is floored to even in both axes, because 4:2:0 chroma has
    /// no half samples to spare.
    @Test func matchedPixelsFloorToEven() {
        let matched = DisplayGeometry.matchedPixels(
            panelPixels: DisplayGeometry.Resolution(width: 2049, height: 1153),
            backingPixels: DisplayGeometry.Resolution(width: 3840, height: 2160))
        #expect(matched == DisplayGeometry.Resolution(width: 2048, height: 1152))
    }

    /// A screen that measured as nothing is not a candidate. Zero pixels is a
    /// failed read, and a stream cannot be started at that size.
    @Test func matchedPixelsIgnoreAnEmptyMeasurement() {
        let matched = DisplayGeometry.matchedPixels(
            panelPixels: DisplayGeometry.Resolution(width: 0, height: 0),
            backingPixels: DisplayGeometry.Resolution(width: 2560, height: 1664))
        #expect(matched == DisplayGeometry.Resolution(width: 2560, height: 1664))
    }
}

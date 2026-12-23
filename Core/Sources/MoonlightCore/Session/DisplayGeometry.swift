import CoreGraphics

/// Turns a display's measurements into a capture resolution to ask the host for.
///
/// Pure arithmetic, kept out of the app layer so it can be tested without a
/// screen. The app reads `NSScreen` and `CGDisplayCopyAllDisplayModes` and hands
/// the numbers in; the split matters because the rule below decides what every
/// "follow my display" stream asks its host to encode, and a rule that
/// load-bearing should not live only where it cannot be exercised.
public enum DisplayGeometry {
    /// Rounds a pixel count down to an even number, never below two.
    ///
    /// 4:2:0 chroma is stored at half resolution in each axis, so an odd width
    /// or height leaves a half-populated chroma sample at the edge. Every capture
    /// size this type produces is even in both axes for that reason. Rounding
    /// down rather than to nearest keeps the size inside what the screen can
    /// show.
    public static func evenFloor(_ pixels: Double) -> Int {
        guard pixels.isFinite, pixels >= 2 else { return 2 }
        let whole = Int(pixels.rounded(.down))
        return whole - (whole % 2)
    }

    /// The framebuffer a screen draws into: its point size times its backing
    /// scale.
    ///
    /// On a display running a default mode this is also the panel's pixel grid.
    /// On a scaled Retina mode it is not, and it is usually larger: a MacBook Air
    /// 13" set to "looks like 1470x956" draws 2940x1912 and the GPU resamples
    /// that down onto a 2560x1664 panel, so the framebuffer is 15% wider than any
    /// pixel the screen owns. ``matchedPixels(panelPixels:backingPixels:)``
    /// reconciles the two.
    ///
    /// Rounded to nearest because the point size and the scale are both exact and
    /// any fractional remainder is a measurement artefact, not a size to floor
    /// away.
    public static func backingPixels(pointSize: CGSize, scale: CGFloat) -> Resolution {
        Resolution(width: Int((pointSize.width * scale).rounded()),
                   height: Int((pointSize.height * scale).rounded()))
    }

    /// One mode a display can run in, cut down to what choosing a capture size
    /// needs. The app builds these from `CGDisplayMode`.
    public struct DisplayMode: Hashable, Sendable {
        /// `CGDisplayModeGetWidth`: the width AppKit reports in points.
        public var pointWidth: Int
        /// `CGDisplayModeGetHeight`.
        public var pointHeight: Int
        /// `CGDisplayModeGetPixelWidth`: the framebuffer this mode draws, which
        /// is twice the point width on a HiDPI mode.
        public var pixelWidth: Int
        /// `CGDisplayModeGetPixelHeight`.
        public var pixelHeight: Int
        /// `CGDisplayModeGetIOFlags` carrying `kDisplayModeNativeFlag`: the mode
        /// drives the panel's own timing instead of handing the GPU something to
        /// resample.
        public var isNative: Bool

        public init(pointWidth: Int, pointHeight: Int,
                    pixelWidth: Int, pixelHeight: Int, isNative: Bool) {
            self.pointWidth = pointWidth
            self.pointHeight = pointHeight
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.isNative = isNative
        }
    }

    /// The panel's own pixel grid, picked out of the modes a display offers, or
    /// nil when the list says nothing usable.
    ///
    /// Three rules in order, because not every display answers the first one.
    /// A DisplayLink adapter, a virtual display, or Sidecar can report modes with
    /// no native flag at all.
    ///
    /// 1. The largest mode flagged native. On a MacBook Air 13" that is the pair
    ///    of 2560x1664 modes, the 1x one and its 1280x832 HiDPI twin, both of
    ///    which draw the panel's 2560x1664 grid.
    /// 2. Failing that, the largest mode the GPU is not scaling, meaning its
    ///    pixel size equals its point size. A 1x mode exists for every HiDPI mode
    ///    once `kCGDisplayShowDuplicateLowResolutionModes` is asked for, and the
    ///    largest of them is the panel.
    /// 3. Failing that, the largest mode of any kind. This can overshoot the
    ///    panel, which is why the caller passes the result through
    ///    ``matchedPixels(panelPixels:backingPixels:)`` rather than using it
    ///    directly.
    public static func panelPixels(from modes: [DisplayMode]) -> Resolution? {
        if let native = largest(modes.filter(\.isNative)) { return native }
        let unscaled = modes.filter {
            $0.pixelWidth == $0.pointWidth && $0.pixelHeight == $0.pointHeight
        }
        if let unscaled = largest(unscaled) { return unscaled }
        return largest(modes)
    }

    /// The capture size for a stream that follows the display: the most pixels
    /// this monitor can actually show, in both axes, floored to even.
    ///
    /// The smaller of the two limits wins, because a picture cannot survive
    /// either one being exceeded. Above the panel's grid the display's own scaler
    /// throws the extra pixels away, and above the framebuffer the compositor
    /// does, so in both directions the host would be encoding detail that no
    /// pixel on the desk ever shows.
    ///
    /// Whichever candidate wins is used whole. Taking the smaller width from one
    /// and the smaller height from the other would invent an aspect ratio neither
    /// the panel nor the framebuffer has, and the stream window locks its shape
    /// to whatever is asked for here.
    ///
    /// This is not the largest a window can be, and deliberately so. A window's
    /// own maximum content size, screen minus menu bar minus Dock minus title
    /// bar, asks hosts for sizes like 2940x1638: one no encoder has a fast path
    /// for, that moves whenever the Dock does, and that has nothing to do with
    /// what the monitor can show. A windowed stream asks for the monitor's size
    /// and scales into whatever window it is given, which is what every other
    /// video on the Mac does.
    public static func matchedPixels(panelPixels: Resolution?,
                                     backingPixels: Resolution) -> Resolution {
        let candidates = [panelPixels, backingPixels]
            .compactMap { $0 }
            .filter { $0.pixelCount > 0 }
        let smaller = candidates.min { $0.pixelCount < $1.pixelCount } ?? backingPixels
        return Resolution(width: evenFloor(Double(smaller.width)),
                          height: evenFloor(Double(smaller.height)))
    }

    /// The largest of a set of modes by pixel count, nil for an empty set.
    private static func largest(_ modes: [DisplayMode]) -> Resolution? {
        modes.map { Resolution(width: $0.pixelWidth, height: $0.pixelHeight) }
            .filter { $0.pixelCount > 0 }
            .max { $0.pixelCount < $1.pixelCount }
    }

    /// A capture size in whole pixels.
    public struct Resolution: Hashable, Sendable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        /// Area, which is what "larger" means for a screen: a 3440x1440
        /// ultrawide is wider than a 2560x1600 laptop panel and carries fewer
        /// pixels than a 3840x2160 monitor that is narrower than both.
        public var pixelCount: Int { width * height }
    }
}

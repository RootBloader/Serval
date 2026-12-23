import AppKit
import MoonlightCore
import QuartzCore

/// Puts HDR on a window's display for a moment and reads how far the display
/// goes at its current brightness.
@MainActor enum HeadroomProbe {
    /// How long to wait for the display. A third-party one needs one frame, and
    /// more on a busy Mac.
    private static let readingLimit = 8

    /// The settled headroom, or nil when the display hasn't got there in 400 ms.
    /// A built-in one takes two seconds, and a covered window never raises it.
    static func settledHeadroom(in window: NSWindow) async -> Double? {
        // A sublayer, because SwiftUI's hosting view doesn't draw a subview it
        // didn't make.
        guard let content = window.contentView?.layer,
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        // One black point, on an edge and clear of the window's rounded corners.
        // macOS goes by the headroom a color is tagged with, not by how bright
        // it is.
        let probe = CALayer()
        probe.frame = CGRect(x: content.bounds.midX, y: content.bounds.minY, width: 1, height: 1)
        probe.zPosition = 1
        probe.backgroundColor = CGColor(headroom: 10_000 / Float(VideoToolboxRenderer.exactReferenceWhiteNits),
                                        colorSpace: space, red: 0, green: 0, blue: 0, alpha: 1)
        probe.preferredDynamicRange = .high
        probe.toneMapMode = .never
        content.addSublayer(probe)
        defer { probe.removeFromSuperlayer() }
        CATransaction.flush()

        var readings: [Double] = []
        while readings.count < readingLimit {
            try? await Task.sleep(for: .milliseconds(50))
            guard let screen = window.screen else { return nil }
            readings.append(Double(screen.maximumExtendedDynamicRangeColorComponentValue))
            if let settled = SettledHeadroom.atLaunch(readings) { return settled }
        }
        return nil
    }
}

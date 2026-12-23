import AVFoundation
import CServalLog
import CoreVideo
import QuartzCore

/// The layer a stream is shown in, with two ways to show a frame.
///
/// `AVSampleBufferDisplayLayer` fits PQ video to the display with a tone curve
/// that can't be turned off: the layers it draws with ignore `toneMapMode`. On
/// a display with 3.6x headroom, that curve shows a 100-nit grey 24% too bright
/// and a 1000-nit highlight 28% too dark.
///
/// ``exact`` is a plain layer that takes the decoder's own `IOSurface`. It
/// obeys `toneMapMode`, so ``pqReferenceWhiteNits`` lands on SDR white and
/// every level below the display's peak keeps its ratio to it. Levels above the
/// peak clip. Nothing is copied or converted, and submit-to-display time
/// measured the same as the video layer's at 3440x1440 and 240 Hz.
final class StreamLayer: AVSampleBufferDisplayLayer {
    /// The PQ level macOS puts on SDR white when it doesn't tone-map, on Apple
    /// and third-party displays alike. It's also BT.2408's reference white.
    nonisolated static let pqReferenceWhiteNits = 203

    /// Covers the video layer while a stream shows exact HDR, hidden otherwise.
    ///
    /// `nonisolated(unsafe)` because Core Animation can lay layers out on any
    /// thread that commits a transaction.
    nonisolated(unsafe) let exact = CALayer()

    /// `CALayer` is on the main actor but its initializers aren't, so the
    /// layer is set up here instead of in an `init`.
    @MainActor static func make() -> StreamLayer {
        let layer = StreamLayer()
        let exact = layer.exact
        exact.isOpaque = true
        exact.isHidden = true
        exact.toneMapMode = .never
        exact.preferredDynamicRange = .high
        // Decoded surfaces don't say how bright they get, and a layer that
        // doesn't either never raises the display above its resting headroom:
        // 1.2 on a display that reaches 3.6. PQ goes to 10,000 nits.
        exact.contentsHeadroom = 10_000 / CGFloat(pqReferenceWhiteNits)
        exact.contentsGravity = .resizeAspect
        exact.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                         "hidden": NSNull(), "contentsGravity": NSNull()]
        layer.addSublayer(exact)
        return layer
    }

    /// The video layer doesn't resize sublayers it didn't make.
    override func layoutSublayers() {
        super.layoutSublayers()
        exact.frame = bounds
    }

    /// The view asks for `.resizeAspectFill` when the picture misses the
    /// view's shape by a point or less. Stretching over that point needs no
    /// clipping, which filling would.
    override var videoGravity: AVLayerVideoGravity {
        didSet { exact.contentsGravity = videoGravity == .resizeAspectFill ? .resize : .resizeAspect }
    }
}

/// Puts frames on ``StreamLayer/exact``. Only the presentation queue calls it.
final class ExactPresenter: @unchecked Sendable {
    private nonisolated(unsafe) let layer: CALayer

    /// The frame on the glass, the one replacing it and the one before. The
    /// layer holds each frame's surface but not its pixel buffer, and the
    /// decoder's pool may write to a surface again once the buffer is gone.
    private nonisolated(unsafe) var shown: [CVImageBuffer] = []
    private static let shownLimit = 3

    init(layer: CALayer) { self.layer = layer }

    /// False when the buffer has no surface to show.
    func present(_ imageBuffer: CVImageBuffer) -> Bool {
        guard let surface = CVPixelBufferGetIOSurface(imageBuffer)?.takeUnretainedValue() else { return false }
        ServalLayerShowSurface(layer, surface)
        if shown.count == Self.shownLimit { shown.removeFirst() }
        shown.append(imageBuffer)
        return true
    }

    /// Gives the frames back to the decoder and leaves the last one visible, as
    /// flushing the video layer does.
    func releaseFrames() { shown.removeAll() }

    func clear() {
        ServalLayerShowSurface(layer, nil)
        shown.removeAll()
    }
}

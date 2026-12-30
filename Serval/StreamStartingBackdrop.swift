import AppKit
import Metal
import QuartzCore
import SwiftUI

/// The initial stream connection's full-window picture. SwiftUI owns the
/// entrance and exit opacity; Metal owns only the pixels inside it, so a phase
/// change does not drive a per-frame SwiftUI update.
struct StreamStartingBackdrop: View {
    /// The words on the status card. Each change stirs the picture.
    let stage: String
    let reduceMotion: Bool

    var body: some View {
        StreamStartingMetalView(stage: stage, reduceMotion: reduceMotion)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .ignoresSafeArea()
    }
}

/// Hosts the small, independent Metal renderer used while the stream connects.
private struct StreamStartingMetalView: NSViewRepresentable {
    let stage: String
    let reduceMotion: Bool

    func makeNSView(context: Context) -> NSView {
        StreamStartingBackdropView(stage: stage, reduceMotion: reduceMotion) ?? NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? StreamStartingBackdropView else { return }
        view.stage = stage
        view.reduceMotion = reduceMotion
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        (view as? StreamStartingBackdropView)?.stop()
    }
}

/// Draws the picture into its own `CAMetalLayer`, from its own layout pass.
///
/// The window's opening aspect animation is the hard case, and an `MTKView`
/// handled all three parts of it badly. AppKit hands this view a new size on
/// every frame of that animation, 22 of them in 360 ms on a 60 Hz display, and
/// a 30 Hz `MTKView` answered about half of them; between two draws the
/// compositor stretched the last drawable across the new bounds, which is the
/// wobble at the window edge. `autoResizeDrawable` then allocated a fresh set
/// of drawable textures for every one of those 22 sizes. And the picture was
/// presented on the GPU's own schedule rather than with the bounds change that
/// asked for it, so it arrived a frame late.
///
/// So: one drawable size for the life of the view, the window's aspect handed
/// to the shader instead, a draw inside the layout pass that changed the
/// bounds, and `presentsWithTransaction` to commit the two together.
private final class StreamStartingBackdropView: NSView {
    private static let pixelFormat = MTLPixelFormat.bgra8Unorm_srgb

    private let device: any MTLDevice
    private let renderer: StreamStartingBackdropRenderer
    private var motionLink: CADisplayLink?
    /// Set by a draw from ``layout()``, cleared by the display link. A window
    /// animation drives layout on every frame it changes the bounds, and that
    /// draw already carries the newest time as well as the newest size, so the
    /// link's own picture for that frame would only be overwritten.
    private var didDrawInLayout = false
    private var isStopped = false

    var stage: String {
        didSet {
            guard stage != oldValue, !reduceMotion else { return }
            renderer.step()
        }
    }

    var reduceMotion: Bool {
        didSet {
            guard reduceMotion != oldValue else { return }
            updateMotionLink()
            render()
        }
    }

    init?(stage: String, reduceMotion: Bool) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = StreamStartingBackdropRenderer(
                  device: device, drawableFormat: Self.pixelFormat) else {
            return nil
        }
        self.device = device
        self.renderer = renderer
        self.stage = stage
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("StreamStartingBackdropView is not loaded from a nib")
    }

    // The layer's contents come from a drawable, so AppKit has no bitmap to
    // draw and must not try to make one.
    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = Self.pixelFormat
        layer.framebufferOnly = true
        layer.isOpaque = true
        // A presented drawable is committed by whichever transaction is open
        // when `present()` is called rather than by the GPU when it finishes.
        // Drawing from `layout()` therefore puts the new pixels in the same
        // transaction as the bounds change that asked for them.
        layer.presentsWithTransaction = true
        return layer
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMotionLink()
        updateDrawableSize()
        render()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        render()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // The bounds are what the shader draws the field's proportions for, so
        // every step of the window animation has to reach `layout()`.
        needsLayout = true
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
        render()
        didDrawInLayout = true
    }

    /// Ends the animation before SwiftUI releases the view. A display link
    /// retains its target, so without this the view outlives its own removal.
    func stop() {
        isStopped = true
        motionLink?.invalidate()
        motionLink = nil
    }

    private func updateMotionLink() {
        guard window != nil, !reduceMotion, !isStopped else {
            motionLink?.invalidate()
            motionLink = nil
            return
        }
        guard motionLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(drawFromMotionLink))
        // 60 is smooth for this motion and half the work of a 120 Hz panel's
        // native rate. A resize is not paced by this: those draws come from
        // `layout()`, one per bounds change, however fast AppKit makes them.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60,
                                                        preferred: 60)
        // Common mode, so a resize or a tracking loop cannot stop the motion.
        link.add(to: .main, forMode: .common)
        motionLink = link
    }

    @objc private func drawFromMotionLink(_ link: CADisplayLink) {
        guard !didDrawInLayout else {
            didDrawInLayout = false
            return
        }
        render()
    }

    /// One drawable for the life of the view, sized to the whole display in
    /// backing pixels.
    ///
    /// A window cannot be larger than the display it is on, so a drawable that
    /// covers the display covers every frame of the opening animation, and the
    /// shader is handed the window's own aspect ratio so the field stays in
    /// proportion while the compositor scales that one picture into whatever
    /// bounds the animation has reached. Windowed, that means the picture is
    /// drawn at more pixels than it is shown at and downsampled, which costs
    /// nothing here and removes any chance of a stair-stepped gradient.
    ///
    /// There is no resolution cap. Only one pass runs at this size, four
    /// texture reads a pixel, and the picture stays smooth on a 5K display.
    private func updateDrawableSize() {
        guard let layer = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if layer.contentsScale != scale { layer.contentsScale = scale }

        let display = window?.screen?.frame.size ?? NSScreen.main?.frame.size
        let pixels = CGSize(width: ((display?.width ?? 1920) * scale).rounded(),
                            height: ((display?.height ?? 1080) * scale).rounded())
        guard pixels.width >= 1, pixels.height >= 1,
              layer.drawableSize != pixels else { return }
        layer.drawableSize = pixels
    }

    private func render() {
        guard !isStopped, let layer = metalLayer,
              bounds.width > 0, bounds.height > 0 else { return }
        renderer.render(into: layer,
                        aspect: Float(bounds.width / bounds.height),
                        frozen: reduceMotion)
    }
}

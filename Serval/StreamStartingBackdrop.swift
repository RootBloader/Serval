import AppKit
import Metal
import QuartzCore
import SwiftUI
import Synchronization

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

/// Shows the picture in its own `CAMetalLayer`. ``StreamStartingBackdropLoop``
/// draws it, on a thread of its own.
///
/// The window's opening animation changes this view's bounds 70 times in 360 ms
/// on a 240 Hz display, & all of it runs on the main thread. This view used to
/// draw from `layout()`, once per step, & `nextDrawable()` waits when the GPU or
/// the window server is busy, for up to a second. One open in a trace spent
/// 119 ms of the resize in that wait, which is the window standing still. So the
/// main thread only hands over the window's shape here, & never touches a
/// drawable.
///
/// There's one drawable size for the life of the view. Resizing the drawable
/// with the window would allocate a new set of textures on every step.
private final class StreamStartingBackdropView: NSView {
    private static let pixelFormat = MTLPixelFormat.bgra8Unorm_srgb

    private let device: any MTLDevice
    private let loop: StreamStartingBackdropLoop
    private var hasStarted = false

    var stage: String {
        didSet {
            guard stage != oldValue, !reduceMotion else { return }
            loop.step()
        }
    }

    var reduceMotion: Bool {
        didSet { loop.setFrozen(reduceMotion) }
    }

    init?(stage: String, reduceMotion: Bool) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.device = device
        self.loop = StreamStartingBackdropLoop(frozen: reduceMotion)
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
        // What shows until the first frame arrives, a few frames into the fade.
        let ground = ServalPalette.rgb(ServalPalette.ground)
        layer.backgroundColor = CGColor(srgbRed: CGFloat(ground.x), green: CGFloat(ground.y),
                                        blue: CGFloat(ground.z), alpha: 1)
        return layer
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
        updateAspect()
        guard window != nil, !hasStarted, let metalLayer else { return }
        hasStarted = true
        loop.start(drawingInto: metalLayer)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateAspect()
    }

    /// Ends the drawing thread before SwiftUI releases the view.
    func stop() {
        loop.stop()
    }

    private func updateAspect() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        loop.setAspect(Float(bounds.width / bounds.height))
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
}

/// Draws the picture from a `CAMetalDisplayLink` on its own thread.
///
/// The display link calls back with a drawable that's ready to use, so nothing
/// waits for one. The main thread leaves the window's shape, the connection
/// steps & Reduce Motion behind a lock, & the next frame picks them up. Building
/// the pipelines happens here too, rather than in the click that starts a
/// stream.
nonisolated private final class StreamStartingBackdropLoop: NSObject,
    CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private struct Input {
        var aspect: Float = 0
        var isFrozen: Bool
        var steps = 0
        var isStopped = false
    }

    /// 60 is smooth for this motion & a quarter of the work of a 240 Hz display.
    private static let steadyRate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    /// While the window changes shape, every frame the display can show. Between
    /// two frames the compositor stretches the last picture to the new bounds.
    private static let resizeRate = CAFrameRateRange(minimum: 60, maximum: 240, preferred: 240)

    private let input: Mutex<Input>

    // Only the drawing thread touches these.
    private var renderer: StreamStartingBackdropRenderer?
    private var drawnAspect: Float = 0
    private var hasDrawnFrozen = false
    private var aspectChangedAt: CFTimeInterval = 0
    private var isAtResizeRate = false

    init(frozen: Bool) {
        input = Mutex(Input(isFrozen: frozen))
    }

    func setAspect(_ aspect: Float) { input.withLock { $0.aspect = aspect } }
    func setFrozen(_ frozen: Bool) { input.withLock { $0.isFrozen = frozen } }
    func step() { input.withLock { $0.steps += 1 } }
    /// The thread sees this within a quarter of a second & ends.
    func stop() { input.withLock { $0.isStopped = true } }

    private var isStopped: Bool { input.withLock { $0.isStopped } }

    func start(drawingInto layer: CAMetalLayer) {
        // `CAMetalLayer` isn't marked Sendable. The main thread sets it up
        // before this & changes only its size & scale afterward, which Core
        // Animation allows from any thread.
        nonisolated(unsafe) let layer = layer
        let thread = Thread { [self] in draw(into: layer) }
        thread.name = "Starting Stream Backdrop"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func draw(into layer: CAMetalLayer) {
        guard let device = layer.device,
              let renderer = StreamStartingBackdropRenderer(
                  device: device, drawableFormat: layer.pixelFormat) else { return }
        self.renderer = renderer

        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameRateRange = Self.steadyRate
        link.delegate = self
        link.add(to: .current, forMode: .default)
        // The timeout is for a window that's minimized or covered. Its display
        // link goes quiet, & nothing else would wake this thread to stop.
        while !isStopped {
            autoreleasepool {
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
            }
        }
        link.invalidate()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let now = input.withLock { input in
            defer { input.steps = 0 }
            return input
        }
        guard let renderer, !now.isStopped, now.aspect > 0 else { return }

        let time = CACurrentMediaTime()
        if now.aspect != drawnAspect {
            aspectChangedAt = time
        } else if now.isFrozen, hasDrawnFrozen {
            return
        }
        let isResizing = time - aspectChangedAt < 0.1
        if isResizing != isAtResizeRate {
            isAtResizeRate = isResizing
            link.preferredFrameRateRange = isResizing ? Self.resizeRate : Self.steadyRate
        }

        for _ in 0 ..< now.steps { renderer.step() }
        renderer.render(into: update.drawable, aspect: now.aspect, frozen: now.isFrozen)
        drawnAspect = now.aspect
        hasDrawnFrozen = now.isFrozen
    }
}

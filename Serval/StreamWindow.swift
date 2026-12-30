import AVFoundation
import AppKit
import MoonlightCore
import SwiftUI

/// One curve for the native controls and their stream-owned backdrop. AppKit
/// and SwiftUI begin these from the same capture-state update.
private enum StreamTitlebarMotion {
    static func duration(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? 0.10 : 0.22
    }

    static func animation(reduceMotion: Bool) -> Animation {
        .easeInOut(duration: duration(reduceMotion: reduceMotion))
    }
}

/// The stream, in a window or fullscreen.
///
/// Both look the same: the video fills the surface and the statistics float
/// over a corner. Windowed keeps the ordinary Mac title bar it shares with the
/// rest of the app. Fullscreen has no chrome at all.
struct StreamWindow: View {
    /// How long the backdrop stays up after the window has finished taking the
    /// stream's shape, before it starts dissolving.
    ///
    /// A first decoded frame is not a settled picture. The decoder is still
    /// filling its reorder buffer, the display layer has not been asked to draw
    /// at a steady rate yet, and the host is usually still ramping its encoder
    /// bitrate, so the first frames are the softest ones of the session.
    /// Holding an opaque surface over that and dissolving afterwards means the
    /// stream is already running properly by the time any of it is visible.
    ///
    /// The dissolve itself is another 360 ms on top of this, and the backdrop
    /// stays above the video for all of it, so the real overlap is closer to
    /// half a second.
    private static let streamSettleHold = Duration.milliseconds(220)

    @Bindable var controller: StreamController
    @Bindable var preferences: StreamPreferences
    /// Leaves the stream for the host browser. The flag says whether to stop
    /// the session on the host on the way out: true when a connect is
    /// cancelled mid-launch (the host has already started the session), false when
    /// the stream has already ended and there is nothing to cancel.
    var onExit: (Bool) -> Void
    /// Puts the host browser back at the default launch frame after stream
    /// fullscreen and chrome have been removed. The flag reports whether
    /// `StreamFullscreenMode.exit` already placed the window at that frame.
    var restoreWindow: (NSWindow, Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The starting renderer stays above the first decoded frame until the
    /// shared window has also reached the stream's aspect ratio.
    @State private var hasCompletedInitialWindowTransition = false
    /// And then for ``streamSettleHold`` longer. See that constant.
    @State private var hasSettledOverStream = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Before the first frame, give connection setup its own quiet
            // picture. It leaves as the decoder's layer arrives, or fades back
            // to black if the attempt fails. Reconnects keep the last decoded
            // frame instead and never remount this renderer.
            if showsStartingBackdrop {
                StreamStartingBackdrop(stage: startingStatus.title,
                                       reduceMotion: reduceMotion)
                    // The first decoded frame mounts before this leaves. Keep
                    // the Metal surface above it briefly, then reveal the
                    // picture through a real overlap instead of letting the
                    // opaque video layer hide the outgoing transition.
                    .zIndex(1)
                    .transition(StreamCrossfadeMotion.transition(
                        reduceMotion: reduceMotion))
            }

            // The decoded picture stays mounted from the first frame on. Once
            // anything has streamed the layer holds the last frame it showed,
            // so a later status change floats a toast over it rather than
            // blacking the window out.
            if controller.hasStreamed {
                streamSurface
            }

            // A connecting, reconnecting, interrupted, or ended status. Absent
            // while a stream is actually running and arriving, which is the one
            // state that says nothing, and absent once the user has asked for
            // the end: the way out of a deliberate exit is the browser, not a
            // card about the leaving they chose. Ends the user did not ask for,
            // connection lost or host-terminated, keep their pane and its
            // reconnect offer.
            //
            // An interrupted stream is still running by every other measure,
            // and it gets the same pane: the picture behind it stopped moving
            // seconds before the core will admit the session is over, and this
            // is the only thing on screen that can say so.
            if !controller.phase.isStreaming || controller.isInterrupted
                || isHoldingSpace,
               !controller.userRequestedEnd {
                statusPresentation
                    // The status itself has an intrinsic size. Give its
                    // transition a full-window layout surface so SwiftUI keeps
                    // centering it against the changing content bounds while
                    // AppKit animates the first stream aspect resize. Without
                    // this, the outgoing layer briefly falls back to the new
                    // surface's top-left origin during its opacity fade.
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .center)
                    // Centred on the whole window, as the backdrop is, not on
                    // the part below the title bar. The fullscreen entrance
                    // takes the title bar away when the display is filled, and
                    // a card centred below it would jump up by half its height.
                    .ignoresSafeArea()
                    .zIndex(2)
            }
        }
        // Fullscreen fills the physical display frame,
        // including the usable regions beside a camera housing.
        .ignoresSafeArea(.all, edges: controller.isFullscreen ? .all : [])
        // No fixed minimum height here. A hardcoded 16:9 floor fights the
        // aspect lock on any stream that is not 16:9: an ultrawide window
        // cannot shrink to its correct height and shows bars until it is
        // dragged larger. The minimum is derived from the stream's own shape in
        // `WindowConfigurator` instead.
        .frame(minWidth: 640)
        // A status change crossfades either way. The toast also slides up from
        // the bottom, unless the user asked for reduced motion, where the slide
        // is dropped and only the fade remains (see `statusPresentation`).
        .animation(.easeInOut(duration: 0.28), value: controller.status)
        .navigationTitle(titleBarText)
        .background(WindowConfigurator(isFullscreen: $controller.isFullscreen,
                                       wantsFullscreen: controller.canEnterFullscreen
                                           && (controller.startInFullscreen
                                               ?? (preferences.launchMode == .fullscreen)),
                                       // The display this attempt is sized
                                       // for, not whichever has focus now.
                                       targetScreen: controller.targetScreen,
                                       // Not while connecting. The window takes
                                       // the stream's shape when there is a
                                       // picture to shape it around, keeps it
                                       // while an ended stream's last frame is
                                       // on screen, and changes only when a
                                       // Reconnect's first frame is a
                                       // different shape.
                                       aspectRatio: controller.pictureSize,
                                       animatesAspectResize: !reduceMotion,
                                       showsTitlebar: !controller.isPointerCaptured,
                                       titlebarFadeDuration: StreamTitlebarMotion.duration(
                                           reduceMotion: reduceMotion),
                                       attach: { window, provider, relinquish in
                                           controller.onRelinquishWindow = relinquish
                                           controller.attach(window: window, provider: provider)
                                       },
                                       detach: { controller.detachWindow() },
                                       restoreWindow: restoreWindow,
                                       completeInitialWindowTransition: {
                                           hasCompletedInitialWindowTransition = true
                                       },
                                       enterFullscreen: {
                                           controller.enterFullscreen(window: $0, targetScreen: $1,
                                                                      entrance: $2)
                                       }))
        // Starts only once the window has stopped moving, so the hold is time
        // the stream gets on its own rather than time shared with the resize.
        // Cancelled with the view, so an exit during the hold cannot flip this
        // for whatever comes next.
        .task(id: hasCompletedInitialWindowTransition) {
            guard hasCompletedInitialWindowTransition, !hasSettledOverStream else { return }
            try? await Task.sleep(for: Self.streamSettleHold)
            guard !Task.isCancelled else { return }
            // Animated so the Holding Space card fades with the backdrop,
            // on the backdrop's own curve, instead of vanishing first.
            withAnimation(StreamCrossfadeMotion.animation(reduceMotion: reduceMotion)) {
                hasSettledOverStream = true
            }
        }
    }

    /// The backdrop covers the whole start of a stream and leaves in three
    /// stages: there is a picture, the window has finished moving to the shape
    /// it will keep, and then the stream has had a moment to settle. Those
    /// happen in that order and never overlap, so the dissolve never uncovers a
    /// window that is still going somewhere. A failed connection removes it too
    /// and leaves the ordinary black failure presentation.
    private var showsStartingBackdrop: Bool {
        let stillConnectingOrWaitingForVideo = !controller.hasStreamed
            && (controller.status.isInProgress || controller.phase.isStreaming)
        let takingTheStreamsShape = controller.isStreamEstablished
            && !hasCompletedInitialWindowTransition
        let settlingOverTheStream = controller.isStreamEstablished
            && hasCompletedInitialWindowTransition
            && !hasSettledOverStream
        return stillConnectingOrWaitingForVideo
            || takingTheStreamsShape
            || settlingOverTheStream
    }

    /// The stream is running but the backdrop is still up: waiting for the
    /// first frame, the window taking the stream's shape or filling the
    /// display, and the settle after. The card stays for all of it, with this
    /// in place of the connect stage that finished, rather than leaving the
    /// backdrop empty.
    private var isHoldingSpace: Bool {
        controller.phase.isStreaming && !controller.isInterrupted
            && showsStartingBackdrop
    }

    /// What the card says. The backdrop stirs when it changes.
    private var startingStatus: ConnectionStatus {
        isHoldingSpace ? .connecting(stage: "Holding Space") : controller.status
    }

    private var titleBarText: String {
        controller.host.name
    }

    /// The picture and the overlays that belong to a running stream. Shown for
    /// the whole life of the session once it has started, so the streaming-to-
    /// ended transition never remounts the video layer and the last frame stays
    /// put behind the toast. The statistics, hold prompt, and pointer hint show
    /// only while the stream is actually running; an ended stream is just the
    /// frozen frame with the toast over it.
    private var streamSurface: some View {
        ZStack(alignment: .topTrailing) {
            StreamVideoSurface(controller: controller)

            if !controller.isPointerCaptured, !controller.isFullscreen {
                StreamTitlebarBackdrop()
                    .transition(.opacity)
            }

            // On each fullscreen entry, briefly light only the portions of an
            // edge that touch another macOS display. CursorHandoffGlow owns the
            // one-shot 1.8-second presentation; pointer capture changes cannot
            // insert it again.
            if controller.isFullscreen {
                CursorHandoffGlow(controller: controller)
                    .transition(.opacity)
            }

            if controller.phase.isStreaming {
                if preferences.showStatistics {
                    // The wrapper, not StatisticsOverlay directly, so the
                    // statistics read happens inside its body and each
                    // sample invalidates the overlay alone. Read here, every
                    // tick would re-run this whole body, including the
                    // WindowConfigurator that talks to the window server.
                    StatisticsHUD(controller: controller)
                        .padding(18)
                        .transition(.opacity)
                }

                // Not while the status pane is up: both stacks are anchored to
                // the bottom centre, so an interruption would draw its toast
                // straight over the pointer-released pill. An ended stream
                // already loses these the same way, through `phase.isStreaming`.
                if !controller.isInterrupted {
                    StreamToastStack(controller: controller, reduceMotion: reduceMotion)
                }
            }
        }
        // Drive insertion and removal from the container. Putting the
        // animation only on the inserted material reliably animated its
        // arrival, but its removal could inherit a non-animated capture
        // transaction and disappear in one frame.
        .animation(StreamTitlebarMotion.animation(reduceMotion: reduceMotion),
                   value: controller.isPointerCaptured)
    }

    /// A connecting, reconnecting, or ended status. A centered card before the
    /// first frame, when there is no picture to keep; a floating toast at the
    /// bottom after, over the last frame.
    @ViewBuilder
    private var statusPresentation: some View {
        if controller.hasStreamed, !isHoldingSpace {
            VStack {
                Spacer()
                StreamStatusToast(status: controller.status, code: controller.endingCode, act: act)
                    .padding(.bottom, 26)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(reduceMotion
                        ? .opacity
                        : .move(edge: .bottom).combined(with: .opacity))
        } else {
            // One card from the connect through the settle, so the spinner
            // stays put and only the words change.
            StreamStatusCard(status: startingStatus,
                             code: isHoldingSpace ? nil : controller.endingCode,
                             act: act)
        }
    }

    /// Runs a status action. Reconnect starts the session again; done and
    /// cancel both leave for the host browser and differ only in whether the
    /// host session is quit on the way out. Done follows a stream that has
    /// already ended, so there is nothing to cancel. Cancel interrupts a
    /// connect that has already launched the app on the host, so it must quit
    /// that session or leave the host running a game nobody is streaming.
    private func act(_ action: ConnectionStatus.Action) {
        switch action {
        case .reconnect:
            Task { await controller.begin() }
        case .done:
            onExit(false)
        case .cancel:
            onExit(true)
        }
    }
}

/// A stream-owned backing for the transparent native title bar. The solid
/// part sits behind the traffic lights, then the material and tint fall away
/// together before reaching the ordinary picture. This does not enter the
/// title-bar hierarchy, so AppKit keeps its normal controls and drag handling.
private struct StreamTitlebarBackdrop: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
            LinearGradient(
                colors: [
                    Color(white: 0.035).opacity(0.72),
                    Color(white: 0.07).opacity(0.48),
                    Color(white: 0.10).opacity(0.16),
                    .clear
                ],
                startPoint: .top,
                endPoint: .bottom)
        }
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.96), location: 0),
                    .init(color: .black.opacity(0.86), location: 0.34),
                    .init(color: .black.opacity(0.28), location: 0.74),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom)
        }
        .frame(height: 76)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Owns the video view. A capture change updates this child instead of
/// rebuilding the root window and touching its AppKit title. The overlays are
/// siblings, so their text stays crisp.
private struct StreamVideoSurface: View {
    let controller: StreamController

    var body: some View {
        VideoLayerView(layer: controller.displayLayer,
                       videoSize: controller.streamSize,
                       allowsTitlebarDrag: !controller.isPointerCaptured,
                       hidesCursor: controller.isPointerCaptured,
                       onDisplayChange: { controller.setPresentationDisplay($0) },
                       onClick: { controller.beginCapture() },
                       onHoverChange: {
                           controller.updatePointerHover(
                               inside: $0,
                               streamIsFrontmost: $1)
                       },
                       onTrackpadTouches: { controller.handleTrackpadTouches($0) },
                       onCancelAllTrackpadTouches: { controller.cancelAllTrackpadTouches() },
                       onEditingShortcut: { controller.performEditingShortcut($0) })
            .ignoresSafeArea()
    }
}

/// Where the picture sits inside the view that hosts the video layer.
///
/// The video layer & the pointer viewport both read this, so a host cursor
/// position is a fraction of the picture & not of the black bars beside it. A
/// 3440 by 1440 stream on a 16:10 display covers 0.67 of its height. Mapped
/// over the whole display, the host cursor would sit up to 11% of that height
/// from the Mac's, & a hand movement would travel 0.67 as far down as across.
enum StreamPictureFit {
    /// Points. The most AppKit's rounding of a content size is off by: a
    /// window asked for 562.25 measured 563.
    static let fillTolerance: CGFloat = 1

    /// Whether the layer fills `container` instead of fitting inside it. See
    /// `LayerHostingView.applyVideoGravity()` for why a point is the line.
    static func fills(_ picture: CGSize, in container: CGSize) -> Bool {
        guard picture.width > 0, picture.height > 0 else { return true }
        let fittedHeight = container.width * picture.height / picture.width
        return abs(fittedHeight - container.height) <= fillTolerance
    }

    /// The rectangle the picture covers in `container`, in `container`'s own
    /// coordinates: centred & aspect-fitted, which is what `.resizeAspect`
    /// draws. A filled layer answers with `container` itself: fill crops at
    /// most half a point from each of two edges.
    static func rect(for picture: CGSize, in container: CGRect) -> CGRect {
        guard picture.width > 0, picture.height > 0,
              picture.width.isFinite, picture.height.isFinite,
              container.width > 0, container.height > 0,
              !fills(picture, in: container.size) else { return container }
        // The axis the picture spans keeps the container's own numbers, so an
        // edge shared with the display is the same value & not one rounded
        // through a division.
        let fittedHeight = container.width * picture.height / picture.width
        if fittedHeight <= container.height {
            return CGRect(x: container.minX,
                          y: container.midY - fittedHeight / 2,
                          width: container.width,
                          height: fittedHeight)
        }
        let fittedWidth = container.height * picture.width / picture.height
        return CGRect(x: container.midX - fittedWidth / 2,
                      y: container.minY,
                      width: fittedWidth,
                      height: container.height)
    }
}

/// Hosts the decoder's `CALayer`. A layer-backed `NSView` rather than anything
/// SwiftUI draws, because the frames arrive from a decode thread and never
/// touch SwiftUI's rendering at all.
private struct VideoLayerView: NSViewRepresentable {
    let layer: CALayer
    /// The stream's pixel dimensions, which decide how the layer fills the
    /// view. See `LayerHostingView.applyVideoGravity()`.
    let videoSize: CGSize
    let allowsTitlebarDrag: Bool
    let hidesCursor: Bool
    var onDisplayChange: (CGDirectDisplayID?) -> Void = { _ in }
    var onClick: () -> Void = {}
    var onHoverChange: (Bool, Bool) -> Bool = { _, _ in false }
    var onTrackpadTouches: ([TrackpadTouchSample]) -> Void = { _ in }
    var onCancelAllTrackpadTouches: () -> Void = {}
    var onEditingShortcut: (EditingShortcut.Operation) -> Void = { _ in }

    func makeNSView(context: Context) -> NSView {
        let view = LayerHostingView()
        view.allowedTouchTypes = [.indirect]
        view.wantsRestingTouches = false
        view.hostedLayer = layer
        view.videoSize = videoSize
        view.layer = layer
        // The display layer remains the view's root. Window chrome is outside
        // this content view and is configured by the SwiftUI scene.
        view.wantsLayer = true
        layer.backgroundColor = NSColor.black.cgColor
        view.allowsTitlebarDrag = allowsTitlebarDrag
        view.hidesCursor = hidesCursor
        view.onDisplayChange = onDisplayChange
        view.onClick = onClick
        view.onHoverChange = onHoverChange
        view.onTrackpadTouches = onTrackpadTouches
        view.onCancelAllTrackpadTouches = onCancelAllTrackpadTouches
        view.onEditingShortcut = onEditingShortcut
        layer.frame = view.bounds
        // Pin the supplied layer to the window's backing scale now and keep it
        // current in `viewDidChangeBackingProperties` when the window moves.
        view.applyBackingScale()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let view = view as? LayerHostingView {
            view.videoSize = videoSize
            view.allowsTitlebarDrag = allowsTitlebarDrag
            view.hidesCursor = hidesCursor
            view.onDisplayChange = onDisplayChange
            view.onClick = onClick
            view.onHoverChange = onHoverChange
            view.onTrackpadTouches = onTrackpadTouches
            view.onCancelAllTrackpadTouches = onCancelAllTrackpadTouches
            view.onEditingShortcut = onEditingShortcut
        }
        // Being in the chain is no use unless something put it there.
        if let window = view.window, window.firstResponder !== view {
            window.makeFirstResponder(view)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Void) {
        guard let view = view as? LayerHostingView else { return }
        view.hidesCursor = false
        view.cancelAllTouches()
        _ = view.onHoverChange?(false, false)
        view.onHoverChange = nil
        view.onDisplayChange?(nil)
    }

    /// Keeps the hosted layer at the view's size through live resize and a
    /// fullscreen transition, without an observer.
    final class LayerHostingView: NSView {
        var hostedLayer: CALayer?

        /// When the pointer is released, the transparent titlebar is still a
        /// real window-drag region. Without this distinction its click-through
        /// lands here and is mistaken for a request to capture the pointer.
        var allowsTitlebarDrag = false

        /// Selects the `CVDisplayLink` for the screen this view occupies.
        var onDisplayChange: ((CGDirectDisplayID?) -> Void)?

        /// Called when the video is clicked, to take the pointer back.
        var onClick: (() -> Void)?

        /// Reports one hover entrance until the pointer leaves the video.
        var onHoverChange: ((Bool, Bool) -> Bool)?

        /// Receives indirect trackpad contacts in top-left normalized space.
        var onTrackpadTouches: (([TrackpadTouchSample]) -> Void)?

        /// Sends the protocol's cancel-all event on focus loss and teardown.
        var onCancelAllTrackpadTouches: (() -> Void)?

        /// Runs one editing operation on the host.
        var onEditingShortcut: ((EditingShortcut.Operation) -> Void)?

        /// Answering `copy:`, `cut:`, `paste:`, `undo:` and `redo:` is not
        /// optional once those Command chords are translated for Windows.
        ///
        /// This app has an Edit menu, and AppKit matches menu key equivalents
        /// inside `sendEvent:`, which is the whole reason Command-Q and
        /// Command-W had to be vetoed at `applicationShouldTerminate` and
        /// `windowShouldClose`. A local monitor that claims the event runs
        /// before that and stops it reaching the menu, so in practice the two
        /// routes are exclusive. "In practice" is not a guarantee to build a
        /// clipboard on: both routes call the same
        /// `StreamInputController.performClipboardOperation`, and the input
        /// controller refuses a keystroke the captured route already acted on
        /// by comparing the AppKit event timestamp. The operation happens once
        /// whichever route gets there.
        @objc func copy(_ sender: Any?) {
            onEditingShortcut?(.copy)
        }

        @objc func cut(_ sender: Any?) {
            onEditingShortcut?(.cut)
        }

        @objc func paste(_ sender: Any?) {
            onEditingShortcut?(.paste)
        }

        @objc func undo(_ sender: Any?) {
            onEditingShortcut?(.undo)
        }

        @objc func redo(_ sender: Any?) {
            onEditingShortcut?(.redo)
        }

        /// `selectAll(_:)` is the one of these that `NSResponder` already
        /// declares, so this overrides rather than adds.
        override func selectAll(_ sender: Any?) {
            onEditingShortcut?(.selectAll)
        }

        private var touchIDs = TrackpadTouchIDAllocator<ObjectIdentifier>()
        private var becomeKeyObserver: (any NSObjectProtocol)?
        private var resignKeyObserver: (any NSObjectProtocol)?
        private var screenObserver: (any NSObjectProtocol)?
        private var hoverTrackingArea: NSTrackingArea?
        private var pointerIsInside = false
        private var hoverEntranceConsumed = false

        /// Cursor hiding through Core Graphics can be undone when AppKit
        /// updates the cursor for an inactive window. A transparent cursor rect
        /// keeps the video surface hidden in that case without changing the
        /// cursor shown over any covering window.
        private static let transparentCursor = NSCursor(
            image: NSImage(size: NSSize(width: 1, height: 1)),
            hotSpot: .zero)

        var hidesCursor = false {
            didSet {
                guard hidesCursor != oldValue else { return }
                invalidateFrontmostProbe()
                window?.invalidateCursorRects(for: self)
                applyCursorIfFrontmost(force: true)
            }
        }

        /// One click, not two. Without this the click that brings the window
        /// forward is swallowed by the activation and the user has to click
        /// again to actually capture the pointer.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        /// The beep is `NSResponder.noResponder(for:)`, which is what happens
        /// when a key event runs off the end of the responder chain without
        /// anything handling it. The event monitor is meant to swallow keys
        /// before they are ever dispatched, and the log says it does for every
        /// key it sees, but relying on that being true in every window state is
        /// how this survived several attempts to fix it.
        ///
        /// So the chain gets an end. This view takes first responder and eats
        /// key events itself, which makes the beep impossible rather than
        /// unlikely. Key equivalents are matched in `performKeyEquivalent`
        /// before `keyDown` is ever called, so the menu bar is unaffected.
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {}
        override func keyUp(with event: NSEvent) {}
        override func flagsChanged(with event: NSEvent) {}

        /// Active-always tracking is the mouse analogue of Universal Control:
        /// it notices entry while another app is active. `mouseMoved` covers a
        /// pointer that entered the view behind an overlapping window and then
        /// reached an exposed part without crossing the stream's outer bounds.
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard hoverTrackingArea == nil else { return }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved,
                          .cursorUpdate, .activeAlways, .inVisibleRect],
                owner: self)
            addTrackingArea(area)
            hoverTrackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            pointerIsInside = true
            invalidateFrontmostProbe()
            applyCursorIfFrontmost(force: true)
            reportHoverIfNeeded()
        }

        override func mouseMoved(with event: NSEvent) {
            if !pointerIsInside { pointerIsInside = true }
            applyCursorIfFrontmost()
            guard !reportedLetterbox(at: event) else { return }
            reportHoverIfNeeded()
        }

        override func mouseExited(with event: NSEvent) {
            pointerIsInside = false
            pointerIsOnLetterbox = false
            invalidateFrontmostProbe()
            hoverEntranceConsumed = false
            _ = onHoverChange?(false, false)
        }

        /// True while the pointer is on a letterbox bar: inside this view &
        /// off the picture. The first event of each visit reports the pointer
        /// as having left the stream.
        ///
        /// The bars are part of this view's tracking area, so AppKit sends no
        /// `mouseExited` for them. An edge handoff releases the cursor 2
        /// points outside the picture, which on a letterboxed stream is on a
        /// bar. Without this report the hover entrance stays spent, & moving
        /// back onto the picture leaves the pointer with macOS until a click,
        /// where the same movement across the window's edge takes it again.
        private func reportedLetterbox(at event: NSEvent) -> Bool {
            guard let videoSize, event.window === window else {
                pointerIsOnLetterbox = false
                return false
            }
            let picture = StreamPictureFit.rect(for: videoSize, in: bounds)
            // The point of slack is the one the input controller allows
            // before it calls a pointer outside the viewport.
            guard picture != bounds,
                  !picture.insetBy(dx: -1, dy: -1).contains(
                    convert(event.locationInWindow, from: nil)) else {
                pointerIsOnLetterbox = false
                return false
            }
            if !pointerIsOnLetterbox {
                pointerIsOnLetterbox = true
                hoverEntranceConsumed = false
                _ = onHoverChange?(false, false)
            }
            return true
        }

        private var pointerIsOnLetterbox = false

        override func cursorUpdate(with event: NSEvent) {
            // Deliberately not forced. AppKit sends this alongside ordinary
            // pointer movement, not only on a real handover, so forcing here
            // put the window-server round trip straight back on the hot path
            // it was just taken off.
            applyCursorIfFrontmost()
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: hidesCursor ? Self.transparentCursor : .arrow)
        }

        /// Re-asserts the cursor this view wants, when it owns the pointer.
        ///
        /// Throttled as a whole, because both halves are window-server round
        /// trips: the frontmost check below, and `NSCursor.set()` itself, which
        /// reaches the same WindowServer that is compositing the stream. A
        /// 100-second profile found 16% of main-thread samples in the first and
        /// 15% in the second, all of it driven by `mouseMoved:` arriving at the
        /// mouse's polling rate.
        ///
        /// Unlike `setHiddenUntilMouseMoves`, a cursor set here does not expire
        /// when the mouse moves, so re-asserting it a thousand times a second
        /// bought nothing. `force` is for the moments that genuinely change the
        /// answer: entering the view, AppKit handing the cursor over, and the
        /// hidden state itself flipping.
        private func applyCursorIfFrontmost(force: Bool = false) {
            guard pointerIsInside else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if !force, let last = lastCursorAssert,
               now - last < Self.frontmostProbeInterval {
                return
            }
            guard isFrontmostAtPointer() else { return }
            lastCursorAssert = now
            (hidesCursor ? Self.transparentCursor : .arrow).set()
        }

        private var lastCursorAssert: TimeInterval?

        private func reportHoverIfNeeded() {
            guard pointerIsInside, !hoverEntranceConsumed, window != nil else { return }
            hoverEntranceConsumed = onHoverChange?(true, isFrontmostAtPointer()) ?? false
        }

        /// Whether this window is the one directly under the pointer.
        ///
        /// The answer comes from `+[NSWindow windowNumberAtPoint:...]`, which
        /// reaches `SLSCopyWindowRoutingRecordsForScreenLocation` and blocks
        /// this thread until WindowServer replies. It is asked here because a
        /// mouse-moved event alone does not mean the view is frontmost: the
        /// active-always tracking area that Caracal hover capture needs
        /// delivers motion while another window is over the video.
        ///
        /// It is cached because `mouseMoved:` arrives at the mouse's polling
        /// rate. A 1000 Hz mouse produced a thousand blocking round trips a
        /// second to the same process compositing the stream, and a 100-second
        /// profile put 32% of all main-thread samples inside this one call.
        /// The main thread cannot receive events while it is blocked, so the
        /// pointer the check exists to draw correctly was the thing it made
        /// stutter.
        ///
        /// The cached answer changes only when the pointer crosses a window
        /// boundary or window ordering changes, neither of which happens at
        /// polling rate. Entering, leaving, and key changes drop it, so a real
        /// transition is still picked up at once.
        private func isFrontmostAtPointer() -> Bool {
            guard let window, window.windowNumber > 0 else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            if let probe = frontmostProbe,
               now - probe.time < Self.frontmostProbeInterval {
                return probe.answer
            }
            let answer = NSWindow.windowNumber(
                at: NSEvent.mouseLocation,
                belowWindowWithWindowNumber: 0) == window.windowNumber
            frontmostProbe = (now, answer)
            return answer
        }

        /// Forgets the cached answer, for a change that can move this window
        /// above or below the pointer.
        func invalidateFrontmostProbe() {
            frontmostProbe = nil
            lastCursorAssert = nil
        }

        /// Ten times a second at worst. Longer than any run of mouse-moved
        /// events and far shorter than anyone notices a cursor shape.
        private static let frontmostProbeInterval: TimeInterval = 0.1

        private var frontmostProbe: (time: TimeInterval, answer: Bool)?

        /// Takes focus as soon as it is in a window, and again whenever that
        /// window becomes key.
        ///
        /// Setting it from `updateNSView` alone was not enough: the log showed
        /// the window itself holding first responder for a third of the key
        /// events, and a key event that reaches `NSWindow` with nothing below
        /// it is exactly what `NSBeep` is for. Clicking the video was what put
        /// this view in the chain, which is why clicking made the beeping stop.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let becomeKeyObserver {
                NotificationCenter.default.removeObserver(becomeKeyObserver)
                self.becomeKeyObserver = nil
            }
            if let resignKeyObserver {
                NotificationCenter.default.removeObserver(resignKeyObserver)
                self.resignKeyObserver = nil
            }
            if let screenObserver {
                NotificationCenter.default.removeObserver(screenObserver)
                self.screenObserver = nil
            }
            guard let window else {
                pointerIsInside = false
                hoverEntranceConsumed = false
                _ = onHoverChange?(false, false)
                onDisplayChange?(nil)
                return
            }
            window.makeFirstResponder(self)
            // Now that the real window (and its backing scale) is known, pin the
            // layer's scale to it.
            applyBackingScale()
            reportDisplay()
            // Kept, like its two siblings, because a block observer can only be
            // removed with the token `addObserver` returns. Dropping it left
            // every stream adding one more block that ran on every window
            // activation for the rest of the app's life.
            becomeKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window else { return }
                    self.invalidateFrontmostProbe()
                    window.makeFirstResponder(self)
                }
            }
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    // Losing key means something came over this window, which
                    // is exactly what the cached answer was about.
                    self?.invalidateFrontmostProbe()
                    self?.cancelAllTouches()
                }
            }
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reportDisplay()
                }
            }
        }

        /// Capture is taken here rather than from a SwiftUI tap gesture.
        ///
        /// `acceptsFirstMouse` is an AppKit contract and SwiftUI's gesture
        /// recognisers do not honour it, so the click that activated the window
        /// never reached the overlay's `onTapGesture` and the pointer only came
        /// back on the second or third try.
        override func mouseDown(with event: NSEvent) {
            if allowsTitlebarDrag, isInsideNativeTitlebar(event), let window {
                window.performDrag(with: event)
                return
            }
            onClick?()
        }

        /// Uses AppKit's own titlebar view instead of a fixed height. The title
        /// field and traffic lights live in this view too, but their hit tests
        /// win before an event reaches the video. This handles only the clear
        /// click-through area around them.
        private func isInsideNativeTitlebar(_ event: NSEvent) -> Bool {
            guard let window,
                  let titlebar = window.standardWindowButton(.closeButton)?.superview else {
                return false
            }
            let point = titlebar.convert(event.locationInWindow, from: nil)
            return titlebar.bounds.contains(point)
        }

        override func touchesBegan(with event: NSEvent) {
            forwardTouches(event, matching: .began, as: .down, releasesIdentity: false)
        }

        override func touchesMoved(with event: NSEvent) {
            forwardTouches(event, matching: .moved, as: .move, releasesIdentity: false)
        }

        override func touchesEnded(with event: NSEvent) {
            forwardTouches(event, matching: .ended, as: .up, releasesIdentity: true)
        }

        override func touchesCancelled(with event: NSEvent) {
            forwardTouches(event, matching: .cancelled, as: .cancel, releasesIdentity: true)
        }

        func cancelAllTouches() {
            guard touchIDs.activeCount > 0 else { return }
            onCancelAllTrackpadTouches?()
            touchIDs.removeAll()
        }

        private func forwardTouches(_ event: NSEvent,
                                    matching phase: NSTouch.Phase,
                                    as remotePhase: TrackpadTouchPhase,
                                    releasesIdentity: Bool) {
            var samples: [TrackpadTouchSample] = []
            for touch in event.touches(matching: phase, in: self) {
                // `NSTouch.identity` is the stable object across a contact's
                // life; the `NSTouch` wrapping it is not, and is replaced
                // between phases.
                let identity = ObjectIdentifier(touch.identity)
                let pointerID = touchIDs.pointerID(for: identity)
                let position = touch.normalizedPosition
                samples.append(TrackpadTouchSample(
                    pointerID: pointerID,
                    phase: remotePhase,
                    normalizedX: Float(position.x),
                    normalizedY: Float(1 - position.y)))
                if releasesIdentity {
                    touchIDs.release(identity)
                }
            }
            if !samples.isEmpty {
                samples.sort { $0.pointerID < $1.pointerID }
                onTrackpadTouches?(samples)
            }
        }

        override func layout() {
            super.layout()
            // Frame changes on a presentation layer should not animate; the
            // implicit animation would smear the video during a resize.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer?.frame = bounds
            applyVideoGravity()
            CATransaction.commit()
        }

        /// The stream's pixel dimensions, for the gravity rule below.
        var videoSize: CGSize? {
            didSet {
                guard videoSize != oldValue else { return }
                applyVideoGravity()
            }
        }

        /// Fills the view when the difference is smaller than a pixel, fits
        /// inside it when the difference is real.
        ///
        /// A window cannot hold the stream's proportions exactly. AppKit rounds
        /// a content size to whole points and rounds it up: asked for 1000 by
        /// 562.5, a window measured 1000 by 563. `resizeAspect` fits the
        /// picture inside that half-point discrepancy and paints the remainder
        /// with the layer's black background, which is the hairline that ran
        /// down two edges of every windowed stream at every size.
        ///
        /// The threshold is a point, because that is the most AppKit's own
        /// rounding can be wrong by: measured, a window asked for 562.25 came
        /// back 563. Filling costs at most that point off two edges of the
        /// picture, which is two device pixels on a Retina panel and cannot be
        /// seen. Over a point, the window really is a different shape from the
        /// stream, which is a 16:10 display showing a 16:9 desktop in
        /// fullscreen; cropping a tenth of the picture to avoid two honest
        /// black bars would be the wrong trade entirely.
        private func applyVideoGravity() {
            guard let layer = hostedLayer as? AVSampleBufferDisplayLayer,
                  let videoSize, videoSize.width > 0, videoSize.height > 0,
                  bounds.width > 0, bounds.height > 0 else { return }
            // The pointer viewport reads the same rule through
            // `StreamPictureFit.rect(for:in:)`, so the two can't disagree
            // about where the picture is.
            let gravity: AVLayerVideoGravity =
                StreamPictureFit.fills(videoSize, in: bounds.size)
                    ? .resizeAspectFill : .resizeAspect
            if layer.videoGravity != gravity { layer.videoGravity = gravity }
        }

        /// Matches the hosted layer's `contentsScale` to the backing store, so
        /// the decoded frame is presented at the panel's real pixel density
        /// rather than at `CALayer`'s default of 1.0. Fires when the view lands
        /// on a display and again whenever it moves to one with a different
        /// scale, which is a Retina-to-1x drag between screens.
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            applyBackingScale()
            reportDisplay()
        }

        /// A temporarily unavailable screen is not a display change. Passing
        /// nil would stop the display link, build one spanning all displays,
        /// and replace it again as AppKit completes the transition.
        private func reportDisplay() {
            guard let displayID = window?.screen?.displayID else { return }
            onDisplayChange?(displayID)
        }

        func applyBackingScale() {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            guard let hostedLayer, hostedLayer.contentsScale != scale else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedLayer.contentsScale = scale
            CATransaction.commit()
        }

    }
}

/// Drives custom fullscreen and the stream's content aspect while SwiftUI owns
/// the ordinary window chrome.
private struct WindowConfigurator: NSViewRepresentable {
    @Binding var isFullscreen: Bool
    let wantsFullscreen: Bool
    /// Which screen a fullscreen stream should open on, so the window is moved
    /// there before entering fullscreen. `nil` leaves it where it is.
    let targetScreen: NSScreen?
    /// The stream's pixel dimensions, so the window can be held to its shape.
    let aspectRatio: CGSize?
    /// Uses AppKit's own smooth window resize unless Reduce Motion is enabled.
    let animatesAspectResize: Bool
    /// Pointer capture is the one thing that takes the title bar away, the same
    /// state that owns the blur and the pointer-released pill.
    let showsTitlebar: Bool
    /// Shared with the SwiftUI material transition so AppKit's title, traffic
    /// lights, and their backing reach each endpoint together.
    let titlebarFadeDuration: TimeInterval
    /// Handed the window as soon as it exists, so input can start guarding it,
    /// along with a way to ask which window hosts the view right now and a
    /// callback that hands the window back to the browser immediately when the
    /// stream ends.
    let attach: (NSWindow, @escaping () -> NSWindow?, @escaping () -> Void) -> Void
    /// Called when this view leaves for good, which is when the browser comes
    /// back. Guarding is armed by ``attach`` and has to be disarmed by
    /// something with the same lifetime, or a monitor installed by the last
    /// update before the stream ended stays installed over the browser.
    let detach: () -> Void
    /// Restores the browser frame after every stream-owned window property has
    /// gone back. Kept by the coordinator for static dismantling.
    let restoreWindow: (NSWindow, Bool) -> Void
    /// Releases the starting backdrop after the first stream-owned frame
    /// transition is actually finished, rather than after a guessed delay.
    let completeInitialWindowTransition: @MainActor @Sendable () -> Void
    /// Enters the stream's fullscreen mode, with the dim-and-fill entrance when
    /// one is given. The controller owns this because it also owns input
    /// capture and presentation preferences.
    let enterFullscreen: (NSWindow, NSScreen?, StreamFullscreenMode.Entrance?) -> Bool
    func makeNSView(context: Context) -> NSView {
        context.coordinator.detach = detach
        context.coordinator.restoreWindow = restoreWindow
        return NSView()
    }

    func updateNSView(_ view: NSView, context: Context) {
        // Kept on the coordinator because `dismantleNSView` is static and has
        // no other way back to the controller. Set on the way in as well, so
        // the teardown half never depends on an update having run.
        context.coordinator.detach = detach
        context.coordinator.restoreWindow = restoreWindow
        if view.window != nil {
            // Pointer capture updates an already-mounted view. Apply its
            // AppKit half now, in the same run-loop turn in which SwiftUI
            // commits the blur, rather than making the chrome one frame late.
            configureWindow(for: view, coordinator: context.coordinator)
        } else {
            // The first update can precede attachment to the scene's window.
            // Retry that one attachment at the end of the current turn.
            DispatchQueue.main.async { [view] in
                configureWindow(for: view, coordinator: context.coordinator)
            }
        }
    }

    private func configureWindow(for view: NSView, coordinator: Coordinator) {
        guard !coordinator.isDismantled, let window = view.window else { return }
        attach(
            window,
            { [weak view] in view?.window },
            { [weak view, weak coordinator] in
                coordinator?.teardownWindowIfNeeded(view: view)
            })
        coordinator.window = window
        coordinator.holdPictureShape(of: window)
        // The fullscreen entrance moves the window and fades its chrome itself
        // until the display is filled. Anything applied here meanwhile would
        // fight it, the title bar fade first of all.
        guard !StreamFullscreenMode.isEntering(window) else { return }

        let isFullScreenNow = window.styleMask.contains(.fullScreen)
            || StreamFullscreenMode.isActive(window)
        isFullscreen = isFullScreenNow

        // Custom fullscreen has already saved and replaced the window's shape.
        // Do not apply windowed aspect or collection settings until that state
        // has been restored.
        guard !isFullScreenNow else {
            (window as? StreamPresentationWindow)?.enforcesLiveResizeMinimum = false
            if wantsFullscreen { coordinator.hasAutoEntered = true }
            coordinator.maintainFullscreenChrome(on: window)
            return
        }
        if let presentationWindow = window as? StreamPresentationWindow {
            presentationWindow.setLiveResizeMinimumContentSize(windowedMinimumContentSize)
            presentationWindow.enforcesLiveResizeMinimum = true
        }
        coordinator.installStreamChrome(on: window,
                                        showsTitlebar: showsTitlebar,
                                        fadeDuration: titlebarFadeDuration,
                                        optimizesForVideo: aspectRatio != nil)
        // The collection behavior is not set here. Fullscreen capability
        // belongs to `StreamController.updateFullscreenCapability()`, which
        // grants it exactly while the stream can use it; setting it from this
        // update too would take it away again on the next windowed pass.

        // Set when a stream that opens fullscreen gets the dim-and-fill
        // entrance: the window grows from where it is, and this is the frame
        // Exit Full Screen puts it at afterwards.
        var entranceRestoringFrame: NSRect?

        // Hold the window to the stream's shape so dragging a corner
        // cannot letterbox the picture or crop it.
        if let aspectRatio, aspectRatio.width > 0, aspectRatio.height > 0 {
            // Everything from here to the move below is a constraint, not a
            // motion, and the window must not move for any of it. AppKit does
            // not agree by default: it preserves a window's content rect across
            // a style change and its minimum across a size change, either of
            // which lands as an instant jump of the title bar's height. Measured
            // first, put back after, so the animation at the end starts from
            // where the window really is and is the only thing that moves it.
            let frameBeforeConstraints = window.frame
            coordinator.isAdjustingFrame = true
            defer { coordinator.isAdjustingFrame = false }

            if window.contentAspectRatio != aspectRatio {
                window.contentAspectRatio = aspectRatio
            }

            // The minimum has to follow the stream's shape too. A minimum with
            // different proportions is a floor the aspect lock cannot get
            // under, and the picture letterboxes against it until the window
            // is dragged bigger.
            window.contentMinSize = windowedMinimumContentSize

            if window.frame != frameBeforeConstraints {
                window.setFrame(frameBeforeConstraints, display: false)
            }

            // A Reconnect can bring a picture of a different shape: it is
            // sized for the display the window is on now, which after docking
            // or undocking is not the one the stream started on. The ratio
            // above only governs the next drag, so without a new frame the
            // window would keep the old shape with the new picture boxed
            // inside it.
            let reshapes = coordinator.hasAppliedInitialStreamFrame
                && !Self.sameShape(coordinator.shapedAspectRatio, aspectRatio)
            if !coordinator.hasAppliedInitialStreamFrame || reshapes {
                // AppKit applies the ratio to the next resize, not to the size
                // the window already has. Give a new stream a useful windowed
                // destination too: aspect-fit inside two thirds of the
                // screen's usable frame, then place it around the current
                // centre and clamp it inward. Both endpoints of the animation
                // therefore avoid the Dock, menu bar, and another display.
                let targetFrame = initialWindowedFrame(for: window,
                                                       aspectRatio: aspectRatio,
                                                       onCurrentScreen: reshapes)
                coordinator.hasAppliedInitialStreamFrame = true
                coordinator.shapedAspectRatio = aspectRatio
                coordinator.recordShapedFrame(targetFrame)
                let moves = !Self.framesMatch(window.frame, targetFrame)
                let animates = moves && animatesAspectResize && window.isVisible
                    && (reshapes || !wantsFullscreen)
                // Only the first entry of a stream that opens fullscreen. A
                // Reconnect's new shape, and fullscreen chosen mid-stream, stay
                // as they were; so does everything under Reduce Motion.
                let entrance = !reshapes && wantsFullscreen
                    && !coordinator.hasAutoEntered
                    && animatesAspectResize && window.isVisible
                ServalLog.event(
                    .streamWindowGeometry,
                    (reshapes ? "stream window taking a new shape:"
                              : "stream window taking its shape:")
                        + " from=\(NSStringFromRect(window.frame))"
                        + " to=\(NSStringFromRect(targetFrame))"
                        + " stream=\(Int(aspectRatio.width))x\(Int(aspectRatio.height))"
                        + " moves=\(moves) animates=\(animates)"
                        + " fullscreen=\(wantsFullscreen) entrance=\(entrance)")
                if entrance {
                    entranceRestoringFrame = targetFrame
                } else if moves {
                    if animates {
                        coordinator.beginInitialAspectResize(
                            window: window,
                            targetFrame: targetFrame,
                            completion: completeInitialWindowTransition)
                    } else {
                        window.setFrame(targetFrame, display: true)
                    }
                }
            }
        } else {
            Self.releaseAspectLock(window)
        }

        // Only ever entered once the stream is actually running, so a host
        // that never answers cannot take over the screen.
        if wantsFullscreen && !coordinator.hasAutoEntered {
            coordinator.hasAutoEntered = true
            if let restoringFrame = entranceRestoringFrame {
                coordinator.isFullscreenEntranceActive = true
                let complete = completeInitialWindowTransition
                let entrance = StreamFullscreenMode.Entrance(
                    restoringFrame: restoringFrame
                ) { [weak coordinator] _ in
                    guard let coordinator else { return }
                    coordinator.isFullscreenEntranceActive = false
                    coordinator.finishInitialWindowTransition(complete)
                }
                if !enterFullscreen(window, targetScreen, entrance) {
                    // Refused, so the stream stays windowed and takes the
                    // shape the entrance would have handed back.
                    coordinator.isFullscreenEntranceActive = false
                    window.setFrame(restoringFrame, display: true)
                }
            } else {
                _ = enterFullscreen(window, targetScreen, nil)
            }
        }

        // An animated windowed resize and the fullscreen entrance complete from
        // their own handlers. Every other path is already at its destination.
        if aspectRatio != nil, !coordinator.isInitialAspectResizeActive,
           !coordinator.isFullscreenEntranceActive {
            coordinator.finishInitialWindowTransition(completeInitialWindowTransition)
        }
    }

    /// Frees the window's shape when the stream view goes away.
    ///
    /// Returning to the host browser removes this view rather than updating it
    /// with no ratio, so without this the browser window stays locked to the
    /// proportions of the last game that was streamed.
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.teardownWindowIfNeeded(view: view)
    }

    /// `resizeIncrements` and `contentAspectRatio` are mutually exclusive in
    /// AppKit, so setting one to its default is how the other is cleared.
    static func releaseAspectLock(_ window: NSWindow) {
        window.resizeIncrements = NSSize(width: 1, height: 1)
        let minimumContentSize = HostBrowserLayout.minimumContentSize()
        if let presentationWindow = window as? StreamPresentationWindow {
            presentationWindow.setLiveResizeMinimumContentSize(minimumContentSize)
            presentationWindow.enforcesLiveResizeMinimum = true
        }
        window.contentMinSize = minimumContentSize
        window.minSize = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: minimumContentSize)).size
    }

    private var windowedMinimumContentSize: NSSize {
        let minimumWidth: CGFloat = 640
        guard let aspectRatio, aspectRatio.width > 0, aspectRatio.height > 0 else {
            return NSSize(width: minimumWidth, height: 400)
        }
        // The same rule for the floor. A minimum off the ratio is a size the
        // aspect lock cannot get under, so the picture letterboxes against it
        // for as long as the window is held at its smallest.
        return StreamPresentationWindow.aspectExactContentSize(
            NSSize(width: minimumWidth,
                   height: minimumWidth * aspectRatio.height / aspectRatio.width),
            ratio: aspectRatio)
    }

    /// The ordinary stream window occupies at most two thirds of the usable
    /// screen in either dimension. Aspect fitting makes one dimension exactly
    /// that large and leaves the other to the stream's shape.
    private func initialWindowedFrame(for window: NSWindow,
                                      aspectRatio: NSSize,
                                      onCurrentScreen: Bool = false) -> NSRect {
        let screens = NSScreen.screens
        let requestedScreen = wantsFullscreen && !onCurrentScreen
            ? targetScreen : window.screen
        let screen = Self.liveScreen(matching: requestedScreen, in: screens)
            ?? Self.liveScreen(matching: window.screen, in: screens)
            ?? screens.first
        guard let screen else { return window.frame }

        let visible = screen.visibleFrame
        guard visible.width > 0, visible.height > 0 else { return window.frame }

        let fraction: CGFloat = 2.0 / 3.0
        let boundingFrame = NSRect(
            origin: .zero,
            size: NSSize(width: visible.width * fraction,
                         height: visible.height * fraction))
        let availableContent = window.contentRect(forFrameRect: boundingFrame).size
        let scale = min(availableContent.width / aspectRatio.width,
                        availableContent.height / aspectRatio.height)
        guard scale.isFinite, scale > 0 else { return window.frame }

        // As close to the stream's proportions as a window gets, rather than
        // each dimension rounded to its own whole point, which was half the
        // black hairline this used to draw down two edges of every windowed
        // stream.
        let contentSize = StreamPresentationWindow.aspectExactContentSize(
            NSSize(width: aspectRatio.width * scale,
                   height: aspectRatio.height * scale),
            ratio: aspectRatio)
        var target = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: contentSize))
        // Only ever a fallback: the bounding frame above is two thirds of the
        // usable screen, so a fitted frame cannot exceed it. Clamping either
        // dimension on its own would put the ratio back off.
        if target.width > visible.width || target.height > visible.height {
            target.size.width = min(target.width, visible.width)
            target.size.height = min(target.height, visible.height)
        }

        // Preserve the window's centre on its current screen. When a fullscreen
        // preference points at another display, begin at that display's centre
        // instead. Clamping redirects any growth that would cross an edge into
        // the free space on the opposite side.
        let staysOnCurrentScreen = screen.frame.intersects(window.frame)
        let centre = staysOnCurrentScreen
            ? NSPoint(x: window.frame.midX, y: window.frame.midY)
            : NSPoint(x: visible.midX, y: visible.midY)
        let maximumX = max(visible.minX, visible.maxX - target.width)
        let maximumY = max(visible.minY, visible.maxY - target.height)
        target.origin.x = min(max((centre.x - target.width / 2).rounded(), visible.minX),
                              maximumX)
        target.origin.y = min(max((centre.y - target.height / 2).rounded(), visible.minY),
                              maximumY)
        return target
    }

    private static func liveScreen(matching requested: NSScreen?,
                                   in screens: [NSScreen]) -> NSScreen? {
        guard let requested else { return nil }
        if requested.displayID != 0,
           let match = screens.first(where: { $0.displayID == requested.displayID }) {
            return match
        }
        return screens.first(where: { $0.frame == requested.frame })
    }

    /// Whether two stream sizes have the same proportions, to within the
    /// rounding a host can apply when it picks its closest mode.
    private static func sameShape(_ lhs: CGSize?, _ rhs: CGSize) -> Bool {
        guard let lhs, lhs.width > 0, lhs.height > 0,
              rhs.width > 0, rhs.height > 0 else { return false }
        let left = lhs.width / lhs.height
        let right = rhs.width / rhs.height
        return abs(left - right) <= 0.005 * right
    }

    private static func framesMatch(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 1
            && abs(lhs.minY - rhs.minY) <= 1
            && abs(lhs.width - rhs.width) <= 1
            && abs(lhs.height - rhs.height) <= 1
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        /// Auto-fullscreen happens once per stream. Without this, leaving
        /// fullscreen by hand would be undone on the next view update.
        var hasAutoEntered = false
        /// The stream window currently hosting this representable.
        weak var window: NSWindow?
        /// Set from `makeNSView` and every `updateNSView`, called once from
        /// `teardownWindowIfNeeded`.
        var detach: (() -> Void)?
        var restoreWindow: ((NSWindow, Bool) -> Void)?
        private(set) var isDismantled = false
        private(set) var isInitialAspectResizeActive = false
        /// The opening fullscreen entrance is growing the window. Like the
        /// windowed resize, it releases the starting backdrop when it ends.
        var isFullscreenEntranceActive = false
        /// The two-thirds window target is applied once per stream, and again
        /// only when a Reconnect changes the picture's shape. Other updates
        /// must not undo a size the user chose by dragging the window.
        var hasAppliedInitialStreamFrame = false
        /// The stream size that target was built around.
        var shapedAspectRatio: CGSize?
        /// Set while ``configureWindow`` adjusts the window's constraints and
        /// puts its frame back, so ``holdPictureShape(of:)`` does not take
        /// those intermediate frames for something to correct.
        var isAdjustingFrame = false
        /// The last frame the window had in the picture's shape.
        private var shapedFrame: NSRect?
        /// Every display's ID and frame when last looked at, and when that
        /// last changed.
        private var displayArrangement = ""
        private var displaysChangedAt: TimeInterval?
        private var frameObservers: [any NSObjectProtocol] = []
        private weak var heldWindow: NSWindow?
        private var aspectResizeGeneration = 0
        private var hasFinishedInitialWindowTransition = false

        func cancelInitialAspectResize() {
            aspectResizeGeneration += 1
            isInitialAspectResizeActive = false
        }

        /// Releases every stream-owned window setting once, either when
        /// `AppModel.endStream` drops `activeStream` or when SwiftUI dismantles
        /// the view. Running at `endStream` keeps the outgoing dissolve from
        /// lingering at the fullscreen or stream-shaped window size for 360 ms.
        func teardownWindowIfNeeded(view: NSView?) {
            guard !isDismantled else { return }
            isDismantled = true
            cancelInitialAspectResize()
            // Before the window check, not after it. A view that has already
            // been taken out of its window still has a monitor to give back,
            // and that is the case that left Escape swallowed over the browser.
            detach?()
            // The browser is about to be given its own frame back, which is not
            // the picture's shape and must not be undone.
            stopHoldingPictureShape()
            guard let window = view?.window ?? self.window else { return }
            // Leaving fullscreen straight for the browser restores the launch
            // frame in one step rather than jumping to the intermediate 2/3
            // stream frame first.
            let wasFullscreen = StreamFullscreenMode.exit(
                window,
                restoringFrame: { HostBrowserLayout.launchFrame(for: $0, on: $1) })
            if wasFullscreen {
                // `exit` puts back the collection behavior it saved on the way
                // in, and a stream that can use fullscreen had
                // `.fullScreenPrimary` then. `detach` above has already taken
                // that away for the browser, so it comes off again here. Left
                // on, the browser's green button becomes a fullscreen command
                // whose handler (`customFullscreenToggle`) is gone, and it does
                // nothing instead of zooming.
                window.collectionBehavior.remove(.fullScreenPrimary)
                window.collectionBehavior.remove(.fullScreenAuxiliary)
                window.collectionBehavior.insert(.fullScreenNone)
            }
            // After fullscreen exit, not before: that call restores the windowed
            // style mask it saved on the way in.
            restoreChrome()
            WindowConfigurator.releaseAspectLock(window)
            restoreWindow?(window, wasFullscreen)
        }

        /// The window as the browser had it, put back when the stream hands it
        /// over. Nil until the stream has changed something.
        private weak var chromeWindow: NSWindow?
        private var savedFullSizeContentView: Bool?
        private var savedSeparatorStyle: NSTitlebarSeparatorStyle?
        private var savedTitlebarAppearsTransparent: Bool?
        private var savedIsOpaque: Bool?
        private var savedHasShadow: Bool?
        /// The container remains mounted while it fades out. Track the target
        /// separately from `isHidden` so unrelated view updates do not restart
        /// that animation before its completion handler hides it.
        private var titlebarVisibilityTarget: Bool?
        private var titlebarFadeGeneration = 0
        private weak var fadingTitlebarContainer: NSView?

        /// The window a stream wants: the picture fills it, and the title bar
        /// floats over the top of the picture whenever the pointer is released.
        ///
        /// The bar is AppKit's own, at the height the rest of the app has. Its
        /// container fades on the same curve as the custom backing, without
        /// changing its hierarchy or geometry. It is transparent so the bar's
        /// own backing does not paint a strip over the video, and the content
        /// view keeps the whole frame in both states. Moving the frame to make
        /// room for the bar would grow the window a little on every
        /// Command-Tab.
        ///
        /// The other value is about the window rather than the bar. A window
        /// that claims to be translucent is composited with a rounded mask and
        /// an edge highlight painted over the top of the picture. A stream is
        /// an opaque rectangle, and saying so keeps that decoration off it. Its
        /// changing frames also make AppKit redraw a normal window shadow at the
        /// video rate, so the stream drops that decoration until it hands the
        /// window back to the browser.
        func installStreamChrome(on window: NSWindow,
                                 showsTitlebar: Bool,
                                 fadeDuration: TimeInterval,
                                 optimizesForVideo: Bool) {
            if chromeWindow !== window {
                restoreChrome()
                chromeWindow = window
                savedFullSizeContentView =
                    window.styleMask.contains(.fullSizeContentView)
                savedSeparatorStyle = window.titlebarSeparatorStyle
                savedTitlebarAppearsTransparent = window.titlebarAppearsTransparent
                savedIsOpaque = window.isOpaque
                savedHasShadow = window.hasShadow
            }
            // Chrome is appearance, never geometry. AppKit holds a window's
            // content rect still across a style-mask change and moves the frame
            // to do it, so on a window that did not already have
            // `.fullSizeContentView` the line below drops the frame by the
            // height of the title bar, in one step, with nothing animating it.
            // Serval's own window is created with that bit already set, so this
            // costs nothing there and covers every window that reaches here
            // without it.
            let frameBeforeChrome = window.frame

            // Cheap insurance: a window that has lost `.closable` has no close
            // button, and a stream is a bad place to discover that.
            window.styleMask.insert([.titled, .closable, .miniaturizable])
            // The content view takes the whole frame, so the picture runs under
            // the bar rather than starting below it. Kept on in both states:
            // the bar can then be taken away without the content rect, and so
            // the window, changing size.
            window.styleMask.insert(.fullSizeContentView)
            // Transparent so the bar's own backing does not paint a strip over
            // the video. Restored before the style mask in
            // `StreamFullscreenMode.exit`, because AppKit builds the replacement
            // bar out of whatever the window holds at that moment.
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            // And no rule across the first row of video.
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
            // Keep the browser's outside appearance for the whole connection
            // screen. These compositor settings start only with real video,
            // when the aspect transition intentionally changes the window.
            // The stream view paints its own black surface; changing the shared
            // window's backing color here made SwiftUI's browser materials
            // sample pure black for one frame on the way back.
            if optimizesForVideo {
                if !window.isOpaque { window.isOpaque = true }
            }
            if window.hasShadow { window.hasShadow = false }
            setTitlebar(visible: showsTitlebar, on: window,
                        fadeDuration: fadeDuration)

            if window.frame != frameBeforeChrome {
                window.setFrame(frameBeforeChrome, display: false)
            }
        }

        /// AppKit drives the intermediate window frames. SwiftUI and MTKView
        /// therefore receive ordinary bounds changes throughout the animation,
        /// and the completion is the exact handoff point for the backdrop.
        func beginInitialAspectResize(window: NSWindow,
                                      targetFrame: NSRect,
                                      completion: @escaping @MainActor @Sendable () -> Void) {
            guard !isInitialAspectResizeActive else { return }
            isInitialAspectResizeActive = true
            aspectResizeGeneration += 1
            let generation = aspectResizeGeneration

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.36
                context.allowsImplicitAnimation = true
                window.animator().setFrame(targetFrame, display: true)
            } completionHandler: { [weak self, weak window] in
                MainActor.assumeIsolated {
                    guard let self,
                          generation == self.aspectResizeGeneration else { return }
                    self.isInitialAspectResizeActive = false
                    window?.displayIfNeeded()
                    self.finishInitialWindowTransition(completion)
                }
            }
        }

        func finishInitialWindowTransition(
            _ completion: @escaping @MainActor @Sendable () -> Void
        ) {
            guard !hasFinishedInitialWindowTransition else { return }
            hasFinishedInitialWindowTransition = true
            // An immediate aspect match happens inside updateNSView. Defer the
            // observable write until that representable update has returned.
            DispatchQueue.main.async(execute: completion)
        }

        /// Fades the whole native title bar, then hides it, and nothing else.
        ///
        /// `NSTitlebarContainerView`, the close button's grandparent, is the
        /// one view AppKit puts the backing, the title, the toolbar, and all
        /// three standard buttons inside. Its alpha therefore covers the title
        /// and all three lights with the same curve. It is hidden only after a
        /// fade-out finishes, which removes drawing and hit testing without
        /// changing any title-bar geometry.
        private func setTitlebar(visible: Bool, on window: NSWindow,
                                 fadeDuration: TimeInterval) {
            let shouldShow = visible && !StreamFullscreenMode.isActive(window)
            if shouldShow { revealTitlebar(in: window) }
            guard let container = titlebarContainer(in: window) else { return }

            if fadingTitlebarContainer !== container {
                fadingTitlebarContainer = container
                titlebarVisibilityTarget = nil
            }

            let isAtTarget = shouldShow
                ? (!container.isHidden && container.alphaValue >= 0.999)
                : (container.isHidden || container.alphaValue <= 0.001)
            guard titlebarVisibilityTarget != shouldShow || !isAtTarget else { return }

            titlebarVisibilityTarget = shouldShow
            titlebarFadeGeneration += 1
            let generation = titlebarFadeGeneration

            if fadeDuration <= 0 {
                container.alphaValue = shouldShow ? 1 : 0
                container.isHidden = !shouldShow
                return
            }

            if shouldShow {
                // A hidden view cannot animate. Reveal it at the invisible
                // endpoint before asking AppKit for the shared fade-in.
                if container.isHidden {
                    container.alphaValue = 0
                    container.isHidden = false
                }
            } else if container.isHidden {
                container.alphaValue = 0
                return
            }

            NSAnimationContext.runAnimationGroup { context in
                context.duration = fadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                container.animator().alphaValue = shouldShow ? 1 : 0
            } completionHandler: { [weak self, weak container] in
                MainActor.assumeIsolated {
                    guard let self, let container,
                          generation == self.titlebarFadeGeneration,
                          self.titlebarVisibilityTarget == shouldShow else { return }
                    container.alphaValue = shouldShow ? 1 : 0
                    container.isHidden = !shouldShow
                }
            }
        }

        private func titlebarContainer(in window: NSWindow) -> NSView? {
            window.standardWindowButton(.closeButton)?.superview?.superview
        }

        private func revealTitlebar(in window: NSWindow) {
            window.standardWindowButton(.closeButton)?.superview?.isHidden = false
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = false
            }
        }

        /// SwiftUI can update its toolbar after AppKit has already changed the
        /// frame style. Keep the attached toolbar off for the whole borderless
        /// state; no titlebar hierarchy exists to hide in fullscreen.
        func maintainFullscreenChrome(on window: NSWindow) {
            guard window.toolbar?.isVisible == true else { return }
            window.toolbar?.isVisible = false
        }

        /// Keeps the window in the picture's shape across a change of displays.
        ///
        /// macOS remembers where windows were under each display arrangement
        /// and puts them back when that arrangement returns, size included, and
        /// it moves and shrinks windows off a display that goes away. Neither
        /// goes through the aspect lock, which only governs a drag. A stream on
        /// a laptop panel, ended by closing the lid onto an ultrawide, would
        /// come back at the ultrawide frame it last held there, with the
        /// 2560x1664 last frame boxed inside it. This puts back the size the
        /// window last had in the picture's shape, on whichever display it is
        /// on now, and the window changes size again only when a new picture
        /// changes shape.
        ///
        /// Only a resize within a few seconds of the displays changing is
        /// undone. A zoom, or anything else that happens with the displays
        /// left alone, is not.
        func holdPictureShape(of window: NSWindow) {
            guard heldWindow !== window else { return }
            stopHoldingPictureShape()
            heldWindow = window
            displayArrangement = Self.currentDisplayArrangement()
            let center = NotificationCenter.default
            frameObservers.append(center.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.keepPictureShape(of: window)
                }
            })
            // macOS's resize can land either side of AppKit updating its
            // screen list, so the display change checks the window too.
            frameObservers.append(center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    let arrangement = Self.currentDisplayArrangement()
                    // Also posted once a frame through an EDR ramp, with
                    // nothing about the displays themselves changing.
                    guard arrangement != self.displayArrangement else { return }
                    self.displayArrangement = arrangement
                    self.displaysChangedAt = ProcessInfo.processInfo.systemUptime
                    self.keepPictureShape(of: window)
                }
            })
        }

        func stopHoldingPictureShape() {
            for observer in frameObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            frameObservers.removeAll()
            heldWindow = nil
            shapedFrame = nil
            displaysChangedAt = nil
        }

        /// A frame Serval has just given the window for the picture.
        func recordShapedFrame(_ frame: NSRect) {
            shapedFrame = frame
        }

        /// How long after a display change a resize still counts as the
        /// system's doing. Generous, because the restore after a wake can
        /// trail the display change itself.
        private static let displayChangeWindow: TimeInterval = 10

        private func keepPictureShape(of window: NSWindow) {
            guard let shape = shapedAspectRatio,
                  !isAdjustingFrame,
                  !isInitialAspectResizeActive,
                  !StreamFullscreenMode.isActive(window),
                  !window.styleMask.contains(.fullScreen) else { return }
            let content = window.contentRect(forFrameRect: window.frame).size
            if WindowConfigurator.sameShape(shape, content) {
                shapedFrame = window.frame
                return
            }
            guard !window.inLiveResize,
                  let shaped = shapedFrame,
                  let changedAt = displaysChangedAt,
                  ProcessInfo.processInfo.systemUptime - changedAt
                      < Self.displayChangeWindow,
                  let screen = window.screen ?? NSScreen.main else { return }
            let target = Self.frame(size: shaped.size, shape: shape,
                                    around: window.frame, in: screen.visibleFrame,
                                    window: window)
            ServalLog.event(
                .streamWindowGeometry,
                "stream window kept the picture's shape after a display change:"
                    + " from=\(NSStringFromRect(window.frame))"
                    + " to=\(NSStringFromRect(target))"
                    + " stream=\(Int(shape.width))x\(Int(shape.height))")
            isAdjustingFrame = true
            window.setFrame(target, display: true)
            isAdjustingFrame = false
            shapedFrame = window.frame
        }

        /// `size` again, scaled down only if it no longer fits, centred where
        /// the window is now and kept inside the usable part of its display.
        private static func frame(size: NSSize, shape: CGSize, around current: NSRect,
                                  in visible: NSRect, window: NSWindow) -> NSRect {
            var target = NSRect(origin: .zero, size: size)
            if size.width > visible.width || size.height > visible.height {
                let content = window.contentRect(forFrameRect: target).size
                let scale = min(visible.width / size.width, visible.height / size.height)
                let fitted = StreamPresentationWindow.aspectExactContentSize(
                    NSSize(width: content.width * scale, height: content.height * scale),
                    ratio: shape)
                target = window.frameRect(forContentRect: NSRect(origin: .zero, size: fitted))
            }
            let maximumX = max(visible.minX, visible.maxX - target.width)
            let maximumY = max(visible.minY, visible.maxY - target.height)
            target.origin.x = min(max((current.midX - target.width / 2).rounded(),
                                      visible.minX), maximumX)
            target.origin.y = min(max((current.midY - target.height / 2).rounded(),
                                      visible.minY), maximumY)
            return target
        }

        /// Every display's ID and frame, which is what macOS keys its own
        /// window placement on.
        private static func currentDisplayArrangement() -> String {
            NSScreen.screens
                .map { "\($0.displayID)@\(NSStringFromRect($0.frame))" }
                .joined(separator: "|")
        }

        /// The browser comes back in this same window and wants an ordinary
        /// window, so every value goes back exactly as it was found.
        func restoreChrome() {
            guard let window = chromeWindow else { return }
            setTitlebar(visible: true, on: window, fadeDuration: 0)
            if let savedSeparatorStyle { window.titlebarSeparatorStyle = savedSeparatorStyle }
            if let savedTitlebarAppearsTransparent {
                window.titlebarAppearsTransparent = savedTitlebarAppearsTransparent
            }
            if let savedIsOpaque { window.isOpaque = savedIsOpaque }
            if let savedHasShadow { window.hasShadow = savedHasShadow }
            if let savedFullSizeContentView {
                if savedFullSizeContentView {
                    window.styleMask.insert(.fullSizeContentView)
                } else {
                    window.styleMask.remove(.fullSizeContentView)
                }
            }
            chromeWindow = nil
            savedFullSizeContentView = nil
            savedSeparatorStyle = nil
            savedTitlebarAppearsTransparent = nil
            savedIsOpaque = nil
            savedHasShadow = nil
            titlebarVisibilityTarget = nil
            fadingTitlebarContainer = nil
        }
    }
}

/// Owns the overlay's observation scope: reads `controller.statistics` in its
/// own body, so each sample re-renders only these tiles. One sample a second is
/// enough, because it counts every drop in that second and its worst client
/// time sets the warning. Each redraw costs a fullscreen stream about 2 frames
/// at 240 Hz: 238 of 240 shown with one redraw a second. An overlay that's on
/// screen & doesn't change costs none.
private struct StatisticsHUD: View {
    let controller: StreamController

    var body: some View {
        StatisticsOverlay(statistics: controller.statistics,
                          profiling: StreamPreferences.shared.advancedProfiling)
    }
}

/// Owns the observation scope and bottom-edge layout for every stream pill.
///
/// A hold advances at 60 Hz. Keeping those reads here updates only this stack
/// instead of rebuilding the window root and its navigation title every tick.
/// Transient messages keep their arrival order, the active hold follows them,
/// and the released-pointer pill is deliberately last so it owns the bottom.
private struct StreamToastStack: View {
    let controller: StreamController
    let reduceMotion: Bool

    var body: some View {
        let motion = StreamOverlayMotion.animation(reduceMotion: reduceMotion)
        VStack {
            Spacer()
            VStack(spacing: 10) {
                ForEach(controller.toasts) { toast in
                    ToastCapsule(text: toast.text,
                                 systemImage: toast.kind.systemImage,
                                 accent: toast.kind.accent)
                        .transition(StreamOverlayMotion.transition(reduceMotion: reduceMotion))
                        .allowsHitTesting(false)
                }
                if let hold = controller.hold {
                    ToastCapsule(text: hold.label,
                                 systemImage: hold.isCommitted
                                    ? "checkmark.circle.fill"
                                    : "exclamationmark.triangle.fill",
                                 accent: hold.isCommitted ? .servalReady : .servalWarning,
                                 holdStartedAt: hold.startedAt,
                                 holdDuration: StreamController.holdDuration,
                                 holdIsCommitted: hold.isCommitted)
                        .transition(StreamOverlayMotion.transition(reduceMotion: reduceMotion))
                        // Completion is one state change: swap the label,
                        // symbol, and color together instead of fading the
                        // symbol behind the text.
                        .animation(nil, value: hold.isCommitted)
                        .allowsHitTesting(false)
                }
                if let clipboard = controller.clipboardOverlay {
                    ClipboardOverlay(state: clipboard)
                        .transition(StreamOverlayMotion.transition(reduceMotion: reduceMotion))
                        // One state change, not three: the words, the symbol
                        // and the colour go from transferring to done together.
                        .animation(nil, value: clipboard.stage)
                        .allowsHitTesting(false)
                }
                if !controller.isPointerCaptured {
                    ToastCapsule(text: "Pointer Released ⌘U",
                                 systemImage: "lock.rectangle.dashed",
                                 accent: .servalInfo)
                        .transition(StreamOverlayMotion.transition(reduceMotion: reduceMotion))
                        .allowsHitTesting(false)
                }
            }
            // These values change only when a pill arrives, leaves, or changes
            // its words. The hold's two-pixel edge is one Core Animation fill,
            // so it neither invalidates this stack nor inherits its layout
            // animation while the chord is down.
            .animation(motion, value: controller.toasts)
            .animation(motion, value: controller.clipboardOverlay?.id)
            .animation(motion, value: controller.hold != nil)
            .animation(motion, value: controller.hold?.label)
            .animation(motion, value: controller.isPointerCaptured)
            .padding(.bottom, 26)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The stream overlay uses only opacity, scale, and ordinary layout changes.
/// Core Animation can composite those over the video without another renderer
/// or a per-video-frame SwiftUI update. Metal would add a drawable and command
/// submission for work the window server already does.
private enum StreamOverlayMotion {
    static func animation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.24)
    }

    static func transition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .scale(scale: 0.96, anchor: .bottom).combined(with: .opacity)
    }
}

private extension StreamController.TransientToast.Kind {
    var systemImage: String {
        switch self {
        case .pointerOverride: "cursorarrow.rays"
        case .microphone: "mic"
        case .performance: "exclamationmark.triangle.fill"
        case .wifi, .fastLaneDisabled: "wifi.exclamationmark"
        case .mouseInputGated: "exclamationmark.octagon.fill"
        }
    }

    var accent: Color {
        switch self {
        case .pointerOverride, .microphone: .servalInfo
        case .performance, .wifi, .fastLaneDisabled: .servalWarning
        // The error color rather than the warning the others use. Those name
        // something the stream is already doing about itself; this one is
        // costing the user input smoothness until they go and change a macOS
        // setting, and it should not read as one more passing hiccup.
        case .mouseInputGated: .servalError
        }
    }
}

/// The floating numbers, identical in both window modes.
struct StatisticsOverlay: View {
    let statistics: StreamStatistics
    var profiling: Bool = false

    var body: some View {
        VStack(spacing: 6) {
            // Row one, full size: the numbers most likely to explain a bad
            // stream. Frame health, decode-submit time, the three-way delay
            // split, and the live HDR state.
            HStack(spacing: 14) {
                stat("FPS", "\(statistics.framesPerSecond)")
                // Time inside VTDecompressionSessionDecodeFrame itself: with
                // asynchronous decompression that is the handoff to
                // VideoToolbox, not the decode, whose real cost is in "Client".
                stat("Handoff", String(format: "%.1f ms", statistics.decodeMilliseconds))
                // Frames shed in the last second. Every backed-up episode ends
                // by shedding frames, so a warning here is that episode now.
                stat("Drops", "\(statistics.droppedFrames)",
                     warning: statistics.droppedFrames > 0)
                // Renderer depth is deliberately not a tile. A depth of 2
                // against the in-flight ceiling of 3 is the asynchronous
                // decoder's ordinary standing depth, not trouble, so the tile
                // spent most of a healthy stream reading amber and told nobody
                // anything they could act on. Drops and Client are the tiles
                // that say whether depth ever cost a frame. It stays taped as
                // `q` and `qW` for reading a session after the fact.
                // The delay split into whose fault it is: host capturing and
                // encoding, net the frame arriving, client everything this Mac
                // does with it. Client warns on the window's worst, where a
                // stall a mean would hide shows.
                stat("Host", String(format: "%.1f ms", statistics.hostMilliseconds))
                stat("Net", String(format: "%.1f ms", statistics.networkMilliseconds))
                stat("Client", String(format: "%.1f ms", statistics.clientMilliseconds),
                     warning: statistics.worstClientMilliseconds > 16)
                hdrTile
            }
            // Row two, smaller: context and slower-moving health. Conditional
            // tiles appear only when they have something to say, so a tile here
            // never reads blank.
            HStack(spacing: 12) {
                // Received beside decoded: the core hands frames over at the
                // network's rate, the display gets them at the decoder's, so
                // received above decoded is the decoder falling behind.
                stat("Recv", "\(statistics.receivedFramesPerSecond)", compact: true,
                     warning: statistics.receivedFramesPerSecond > statistics.framesPerSecond + 2)
                // The host's worst single frame beside its row-one average. An
                // encoder hitch vanishes into the average, not into this.
                stat("H-max", String(format: "%.1f ms", statistics.worstHostMilliseconds), compact: true)
                if let rtt = statistics.roundTripMilliseconds {
                    stat("RTT", "\(rtt) ms", compact: true)
                }
                if let jitter = statistics.jitterMilliseconds {
                    stat("Jitter", "\(jitter) ms", compact: true)
                }
                // How long input waits on this Mac before it is sent. "idle"
                // rather than 0.0 when nothing is being touched: different
                // states, and a zero would claim the wrong one.
                //
                // The tile follows whichever path the router is acting on.
                // While GameController is authoritative the NSEvent age
                // describes events `PointerMotionRouter.submit` discards, so
                // showing it as the stream's input latency, and turning it
                // coral, reported a number nothing the host received ever
                // paid. With Advanced Profiling on the live path has its own
                // measurement; without it the age still gets shown, because a
                // stale number beats a blank tile, but it does not warn.
                if statistics.motionSource == "g",
                   statistics.motionTiming.gameController.count > 0 {
                    // `GCMouseInput` carries no timestamp, so this path has no
                    // age to compute. The delivery interval is the latency-shaped
                    // number it can produce: 1.0 ms from a 1,000 Hz mouse, and a
                    // worst sitting at one display interval means macOS handed
                    // them over in a refresh burst.
                    stat("Mouse", String(format: "%.1f ms",
                                         statistics.motionTiming.gameController.meanGapMilliseconds),
                         compact: true,
                         warning: statistics.motionTiming.gameController.worstGapMilliseconds > 8)
                } else {
                    stat("Mouse", statistics.inputEventsPerSecond > 0
                         ? String(format: "%.2f ms", statistics.inputAgeMilliseconds)
                         : "idle",
                         compact: true,
                         warning: statistics.motionSource != "g"
                             && statistics.worstInputAgeMilliseconds > 8)
                }
                // Zero frames played after a few seconds separates a silent
                // stream from a working one, and nothing else shows it.
                stat("Audio", statistics.audioFramesPlayed > 0
                     ? String(format: "%.0f ms", statistics.audioBufferMilliseconds)
                     : "silent",
                     compact: true, warning: statistics.audioFramesPlayed == 0)
                if statistics.lostAudioPackets > 0 {
                    stat("A-lost", "\(statistics.lostAudioPackets)", compact: true, warning: true)
                }
                // Underruns and overruns are the two ends of the ring; one
                // climbing while the other stays flat is host-versus-device
                // clock drift.
                if statistics.audioUnderruns > 0 {
                    stat("A-under", "\(statistics.audioUnderruns)", compact: true,
                         warning: statistics.audioUnderruns > 1)
                }
                if statistics.audioOverruns > 0 {
                    stat("A-over", "\(statistics.audioOverruns)", compact: true,
                         warning: statistics.audioOverruns > 1)
                }
                // Advanced Profiling only: the stall probe runs only then, so
                // this tile is present exactly when it carries a real number.
                if profiling {
                    stat("Stall", String(format: "%.1f ms", statistics.mainThreadStallMilliseconds),
                         compact: true, warning: statistics.mainThreadStallMilliseconds > 8)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background { backing }
        // A sample that lands in the same update as a status or capture change
        // would inherit that change's 0.22 to 0.28 s animation, & every step
        // of it is a redraw above the video. Without one, the new text
        // replaces the old in a single commit.
        .transaction { $0.animation = nil }
        .accessibilityElement(children: .combine)
    }

    /// One flat colour & a hairline, sized to the tiles. No shadow, & no
    /// material or blur, which the window server recomputes from the video
    /// underneath on every refresh.
    private var backing: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(.black.opacity(0.55))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.10)))
    }

    /// The live HDR state. "on N.N" is HDR frames on a display with N.N x SDR
    /// headroom; "SDR" in coral is a stream that asked for HDR and is getting
    /// SDR frames from the host; coral on "on" means no headroom, so the
    /// compositor is tone-mapping the PQ frames down before the glass.
    @ViewBuilder private var hdrTile: some View {
        if statistics.hdrActive {
            stat("HDR", String(format: "on %.1f", statistics.edrHeadroom),
                 warning: statistics.edrHeadroom <= 1.0)
        } else if statistics.hdrRequested {
            stat("HDR", "SDR", warning: true)
        } else {
            stat("HDR", "off")
        }
    }

    private func stat(_ label: String, _ value: String, compact: Bool = false, warning: Bool = false) -> some View {
        StatisticTile(label: label, value: value, compact: compact, warning: warning)
            .equatable()
    }
}

/// One label over one number. The overlay's body runs on every sample: a
/// sample carries more fields than the overlay shows, & one of them always
/// moved. A tile is compared by the text & colour it shows, so "FPS 240" twice
/// running doesn't run this body or touch its two text layers.
private struct StatisticTile: View, Equatable {
    let label: String
    let value: String
    let compact: Bool
    let warning: Bool

    var body: some View {
        VStack(spacing: 1) {
            Text(label)
                .font(.system(size: compact ? 8 : 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.45))
            Text(value)
                .font(.system(size: compact ? 11 : 13, weight: .medium, design: .monospaced))
                .foregroundStyle(warning ? Color.servalWarning : .white)
        }
    }
}

/// The one dark capsule every stream overlay toast is drawn as. It can grow
/// into a rounded detail card without changing visual families: the released
/// pointer uses that form for its shortcut list, while transient and hold
/// toasts remain one-line pills.
/// The Handoff-style clipboard pill.
///
/// Deliberately the same capsule as every other stream overlay: it sits in the
/// existing stack, over windowed and custom-fullscreen video alike, takes no
/// hit testing, and opens no window of its own. It says where the text is
/// coming from and nothing about how it gets there. No item id, no sequence, no
/// route name.
private struct ClipboardOverlay: View {
    let state: ClipboardOverlayState

    var body: some View {
        ToastCapsule(text: state.message,
                     systemImage: symbol,
                     accent: accent,
                     // The spinner is for work with no known size. Once a file
                     // reports a fraction the bar says everything the spinner
                     // did and more, so they never appear together.
                     showsActivity: state.stage == .transferring && state.fraction == nil,
                     transferFraction: state.stage == .transferring ? state.fraction : nil)
    }

    private var symbol: String? {
        switch state.stage {
        // The activity spinner takes the symbol's place while the transfer is
        // in flight, so this side of the pill never shows both.
        case .transferring: nil
        // Not a checkmark: nothing has finished. The file is available and its
        // bytes are still on the PC, which is what the icon should say.
        case .ready: "arrow.down.circle"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var accent: Color {
        switch state.stage {
        case .transferring, .ready: .servalInfo
        case .completed: .servalReady
        case .failed: .servalError
        }
    }
}

private struct ToastCapsule: View {
    let text: String
    let systemImage: String?
    let accent: Color
    /// Present only for the held quit/exit chord. The layer below uses these
    /// values directly instead of asking SwiftUI to lay out every progress tick.
    let holdStartedAt: TimeInterval?
    let holdDuration: TimeInterval
    let holdIsCommitted: Bool
    /// Draws a spinner where the symbol would go. The clipboard pill is the
    /// only overlay with work still running behind it.
    var showsActivity = false
    /// How far a file transfer has got, 0 to 1. Drawn in the same strip along
    /// the pill's bottom edge as the held-shortcut countdown, by the same
    /// mechanism: a bar that moves several times a second has no business
    /// going through SwiftUI layout.
    var transferFraction: Double?

    init(text: String, systemImage: String? = nil, accent: Color = .white,
         holdStartedAt: TimeInterval? = nil, holdDuration: TimeInterval = 0,
         holdIsCommitted: Bool = false) {
        self.text = text
        self.systemImage = systemImage
        self.accent = accent
        self.holdStartedAt = holdStartedAt
        self.holdDuration = holdDuration
        self.holdIsCommitted = holdIsCommitted
    }

    init(text: String, systemImage: String?, accent: Color, showsActivity: Bool,
         transferFraction: Double? = nil) {
        self.text = text
        self.systemImage = systemImage
        self.accent = accent
        holdStartedAt = nil
        holdDuration = 0
        holdIsCommitted = false
        self.showsActivity = showsActivity
        self.transferFraction = transferFraction
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if showsActivity {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .scaleEffect(0.68)
                        .frame(width: 20, height: 20)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 20, height: 20)
                        .background(accent.opacity(0.14), in: Circle())
                }
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(3)
                    .contentTransition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        // Warning copy stays compact enough to read as an overlay rather than
        // a banner. Longer mouse and frame warnings wrap within this width.
        .frame(maxWidth: 420)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            shape
                .fill(.black.opacity(0.76))
                .overlay(alignment: .bottomLeading) {
                    // One strip, two possible drivers. A pill is never both a
                    // held shortcut and a file transfer.
                    if let holdStartedAt {
                        GeometryReader { proxy in
                            HoldProgressBar(startedAt: holdStartedAt,
                                            duration: holdDuration,
                                            isCommitted: holdIsCommitted)
                                .frame(width: proxy.size.width, height: 2)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    } else if let transferFraction {
                        GeometryReader { proxy in
                            TransferProgressBar(fraction: transferFraction, accent: accent)
                                .frame(width: proxy.size.width, height: 2)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                }
                .clipShape(shape)
        }
        .overlay {
            shape.strokeBorder(.white.opacity(0.14))
        }
        // A transitioning child is drawn at its destination size while the
        // parent's layout is still interpolating. Clip the foreground as well
        // as the background so help text never paints through the pill edge.
        .clipShape(shape)
    }
}

/// The held shortcut's countdown is a single linear Core Animation rather than
/// a stream of SwiftUI width changes. It remains smooth while `KeyHold` keeps
/// the main thread inside its key-up loop, and starts at elapsed time if the
/// view reaches the window a frame after the physical hold began.
private struct HoldProgressBar: NSViewRepresentable {
    let startedAt: TimeInterval
    let duration: TimeInterval
    let isCommitted: Bool

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.configure(startedAt: startedAt, duration: duration,
                       isCommitted: isCommitted)
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {
        view.configure(startedAt: startedAt, duration: duration,
                       isCommitted: isCommitted)
    }

    final class LayerView: NSView {
        private static let animationKey = "holdProgress"

        private let progressLayer = CALayer()
        private var startedAt: TimeInterval?
        private var duration: TimeInterval = 0
        private var isCommitted = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            progressLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
            progressLayer.cornerRadius = 1
            layer?.addSublayer(progressLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("HoldProgressBar does not load from a coder")
        }

        func configure(startedAt: TimeInterval, duration: TimeInterval,
                       isCommitted: Bool) {
            progressLayer.backgroundColor = NSColor(isCommitted
                ? Color.servalReady : .servalWarning)
                .withAlphaComponent(0.85).cgColor

            if self.startedAt != startedAt || self.duration != duration
                || self.isCommitted != isCommitted {
                self.startedAt = startedAt
                self.duration = duration
                self.isCommitted = isCommitted
                progressLayer.removeAnimation(forKey: Self.animationKey)
            }
            showProgress()
        }

        /// Runs the countdown from wherever the clock says it is.
        ///
        /// Only in a window. Core Animation drops an animation whose layer isn't
        /// in one when a transaction commits, & SwiftUI makes this view before it
        /// attaches it. The bar then sat at its resting width for the whole hold.
        /// Joining a window & every layout come back here, so a countdown that
        /// is missing starts again at the right place.
        private func showProgress() {
            guard let startedAt else { return }
            let safeDuration = max(duration, 0.001)
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
            let fraction = isCommitted ? 1 : min(elapsed / safeDuration, 1)
            guard progressLayer.animation(forKey: Self.animationKey) == nil else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressLayer.transform = CATransform3DMakeScale(fraction, 1, 1)
            CATransaction.commit()

            guard window != nil, fraction < 1 else { return }
            let animation = CABasicAnimation(keyPath: "transform.scale.x")
            animation.fromValue = fraction
            animation.toValue = 1
            animation.duration = safeDuration * (1 - fraction)
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            // Stays at full once it gets there, because the layer itself rests
            // at the width it started from.
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
            progressLayer.add(animation, forKey: Self.animationKey)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            showProgress()
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressLayer.bounds = bounds
            progressLayer.position = CGPoint(x: 0, y: bounds.midY)
            CATransaction.commit()
            showProgress()
        }
    }
}

/// A file transfer's bar, in the same strip and by the same mechanism as
/// ``HoldProgressBar``, but driven by reported bytes rather than by a clock.
///
/// The distinction matters. A held shortcut knows when it will finish, so one
/// linear animation covers the whole countdown and survives a blocked main
/// thread. A transfer knows only how far it has got, and only when a range
/// lands. So each update animates from wherever the bar is to wherever it now
/// belongs, over slightly longer than the gap between ranges, which turns a
/// staircase of eight-megabyte jumps into something continuous.
///
/// Still a `CALayer` taking values directly: this moves several times a second
/// and has no business asking SwiftUI to lay out a view each time.
private struct TransferProgressBar: NSViewRepresentable {
    let fraction: Double
    let accent: Color

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.configure(fraction: fraction, accent: accent)
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {
        view.configure(fraction: fraction, accent: accent)
    }

    final class LayerView: NSView {
        private let progressLayer = CALayer()
        private var shown: Double?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            progressLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
            progressLayer.cornerRadius = 1
            // Starts empty rather than full: the scale is the fraction, and an
            // identity transform would flash a complete bar for one frame
            // before the first range reports.
            progressLayer.transform = CATransform3DMakeScale(0, 1, 1)
            layer?.addSublayer(progressLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("TransferProgressBar does not load from a coder")
        }

        func configure(fraction: Double, accent: Color) {
            progressLayer.backgroundColor = NSColor(accent).withAlphaComponent(0.85).cgColor
            let clamped = min(max(fraction, 0), 1)
            guard shown != clamped else { return }
            let from = shown ?? 0
            shown = clamped

            // Backwards should not happen, since progress is monotonic, but if
            // it ever does, snap rather than animate a bar that appears to undo
            // work that was really done.
            guard clamped > from else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                progressLayer.transform = CATransform3DMakeScale(clamped, 1, 1)
                CATransaction.commit()
                return
            }

            let animation = CABasicAnimation(keyPath: "transform.scale.x")
            animation.fromValue = from
            animation.toValue = clamped
            animation.duration = 0.3
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            progressLayer.transform = CATransform3DMakeScale(clamped, 1, 1)
            progressLayer.add(animation, forKey: "transferProgress")
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressLayer.bounds = bounds
            progressLayer.position = CGPoint(x: 0, y: bounds.midY)
            CATransaction.commit()
        }
    }
}

/// The status glyph: a spinner while a connection is working, or the state's
/// own symbol once it has settled.
private struct StatusGlyph: View {
    let status: ConnectionStatus
    /// Sized for a centered card. Off for the compact toast.
    let large: Bool

    var body: some View {
        if status.isInProgress {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(large ? .large : .small)
        } else if let symbol = status.symbolName {
            Image(systemName: symbol)
                .font(.system(size: large ? 38 : 16, weight: large ? .thin : .regular))
                .foregroundStyle(status.indicator == .error
                                 ? Color.servalError : .white.opacity(large ? 0.5 : 0.8))
        }
    }
}

/// One status action as a button, worded and styled for its role. Reconnect is
/// the default button; leaving is a plain one.
private struct StatusActionButton: View {
    let action: ConnectionStatus.Action
    let act: (ConnectionStatus.Action) -> Void

    var body: some View {
        switch action {
        case .reconnect:
            Button("Reconnect") { act(.reconnect) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        case .done:
            Button("Back to apps") { act(.done) }
                .buttonStyle(.bordered)
        case .cancel:
            Button("Cancel") { act(.cancel) }
                .buttonStyle(.bordered)
        }
    }
}

/// The initial-connect and pre-stream-failure state, centered, before any
/// frame exists to show behind it.
private struct StreamStatusCard: View {
    let status: ConnectionStatus
    /// The ending's diagnostic code, like "SES-040". Printed small under the
    /// detail so a screenshot or a verbal report can be matched to its line in
    /// serval.log.
    var code: String?
    let act: (ConnectionStatus.Action) -> Void

    /// The toolbar's End Stream button remains available while the initial
    /// splash is up, so a second cancel control here only repeats it. Keep the
    /// shared status actions unchanged for the post-stream toast.
    private var cardActions: [ConnectionStatus.Action] {
        status.actions.filter { $0 != .cancel }
    }

    var body: some View {
        VStack(spacing: 12) {
            StatusGlyph(status: status, large: true)
            Text(status.title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                // A new view for new words, so each is drawn once & Core
                // Animation fades them. Text that changes in place is drawn
                // again on every frame of the fade, on the main thread, & a
                // connect goes through up to ten stages in a third of a second.
                .id(status.title)
                .transition(.opacity)
            if let detail = status.detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            if let code {
                Text(code)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.35))
            }
            if !cardActions.isEmpty {
                HStack(spacing: 10) {
                    ForEach(cardActions, id: \.self) { action in
                        StatusActionButton(action: action, act: act)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(40)
    }
}

/// The floating status toast, pinned to the bottom center over the video. A
/// dark rounded card matching the app's other stream overlays: a glyph or
/// spinner, a title with an optional detail under it, and any action on the
/// trailing edge. The detail wraps to as many lines as it needs, because it ends
/// with what to do next.
private struct StreamStatusToast: View {
    let status: ConnectionStatus
    /// The ending's diagnostic code, printed small under the detail line; see
    /// ``StreamStatusCard/code``.
    var code: String?
    let act: (ConnectionStatus.Action) -> Void

    var body: some View {
        HStack(spacing: 12) {
            StatusGlyph(status: status, large: false)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                if let detail = status.detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 320, alignment: .leading)
                }
                if let code {
                    Text(code)
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
            if !status.actions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(status.actions, id: \.self) { action in
                        StatusActionButton(action: action, act: act)
                    }
                }
                .padding(.leading, 4)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.white.opacity(0.12)))
        .frame(maxWidth: 540)
        .padding(.horizontal, 24)
    }
}

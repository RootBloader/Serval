import AppKit
import CMoonlight
import CoreGraphics
import Foundation
import GameController
import Synchronization

/// Sends keyboard and mouse input from this Mac to the host for as long as it
/// holds capture.
///
/// ### How it is driven
///
/// Make one per stream window, hand it the window and call ``beginGuarding()``
/// as soon as that window exists, set ``onCaptureChange`` if the window wants
/// to draw a hint, call ``startCapture()`` when the user clicks the video, and
/// ``endGuarding()`` when the window closes or the stream ends.
///
/// Guarding and capturing are different things, and conflating them caused
/// three separate bugs. **Guarding** lasts as long as the window: a local
/// `NSEvent` monitor is installed, Escape never reaches AppKit (which treats it
/// as cancel and leaves fullscreen), the release chord is answered, and stray
/// keys are swallowed rather than left to reach a responder that does not exist
/// and make the Mac beep. **Capturing** is a state within that, in which every
/// keyboard and mouse event is consumed and forwarded to the host.
///
/// `acceptsMouseMovedEvents` must be on, or no motion arrives. Ordinary capture
/// also requires the stream window to be key. Caracal hover capture is the one
/// exception: AppKit sends pointer events to its active-always tracking surface
/// even while another window keeps keyboard focus, so that path claims pointer
/// events only and leaves key events with the foreground window.
///
/// Capture ends when ``stopCapture()`` is called, when the escape chord is
/// pressed, when the app stops being active (which covers the Cmd-Tab the
/// monitors never see, because the window server handles it first), when the
/// stream's window stops being key, which covers moving to Settings, and when
/// Mission Control opens, which announces itself to nobody and so is watched
/// for (see ``MissionControlWatch``).
///
/// It comes back when Serval comes to the front with no mouse button down, and
/// when Mission Control closes onto the stream's own window. A click is
/// deliberately not one of those ways in; see ``captureOnForeground()``.
///
/// ### Cursor
///
/// Every Cursor Sync acquisition starts from one normalized top-left point.
/// A visible, unrestricted desktop acknowledgement seeds both Serval's
/// normalized cursor and Moonlight's virtual absolute cursor. Default pointer
/// mode then advances by `delta / renderedViewport`: resizing the window or
/// changing stream resolution does not change the fraction of Windows crossed.
/// Hidden, clipped, fullscreen, suppressed, and unknown cursor states bypass
/// that path and send the original relative deltas for Raw Input games.
///
/// Ordinary relative game capture hides the Mac cursor and calls
/// `CGAssociateMouseAndMouseCursorPosition(false)` so moving the mouse stops
/// moving the pointer on this Mac and only produces deltas. Normalized desktop
/// motion captures the same way: keeping the hidden cursor associated routed
/// mouse events through the WindowServer's cursor-update pipeline, which paces
/// delivery at the fullscreen surface's presentation cadence — 16.7 ms batches
/// against a 240 Hz panel's 4.2 ms — and its macOS-accelerated motion drifted
/// from the normalized cursor besides. Every handoff instead warps the still-
/// hidden cursor to the exact crossing point before revealing it there.
/// The keyboard path needs a parking step because macOS still hit-tests a click
/// at the hidden cursor's position; leaving it over another window lets that
/// click switch focus before this app can consume it. A relative lock is undone
/// by ``stopCapture()``, by `deinit` if the controller is dropped while
/// capturing, and by the process exiting. If any of those three stopped working
/// the user would be left with a Mac whose pointer does not move, which is why
/// cursor state lives in its own locked object: a `@MainActor` class's `deinit`
/// is not isolated and cannot touch main-actor state, but it can release that.
///
/// ### Cost
///
/// Every handler here runs on the main thread inside AppKit's event dispatch,
/// so it does the arithmetic and calls into the C core, and nothing else. No
/// logging, no allocation on the motion, button, or scroll paths, and no
/// `await`: the `LiSend*` functions queue onto the core's own input thread and
/// return immediately.
@MainActor
public final class StreamInputController {
    /// Whether input is being captured and forwarded.
    public private(set) var isCapturing = false

    /// How long captured mouse-move and drag events waited between their
    /// `NSEvent` stamp and Serval handing them to the protocol core, over the
    /// current sampling window.
    ///
    /// This is the client's share of input latency and nothing else. It does
    /// not include time inside the mouse hardware, the network, or the host, so
    /// a small number here does not mean a game feels responsive; it means this
    /// measured client segment is not the reason it does not.
    public private(set) var inputAge = InputAgeStatistics()

    /// Native cursor ownership and the Caracal handoff protocol.
    public let cursorSync = CursorSyncCoordinator()

    /// Where one relative sample is acted on without waiting for the main actor.
    ///
    /// This controller stays the only place the policy is *decided*. What moves
    /// is the acting on it: every state change that could alter the answer calls
    /// ``publishPointerPolicy()``, and the sample path reads that one published
    /// word and nothing else. See ``PointerMotionRouter``.
    public let motionRouter: PointerMotionRouter

    /// Installed by the live session once its encrypted control connection is
    /// available. The AppKit event path only creates a small value packet; the
    /// C core owns the actual network send.
    public var cursorSyncPacketSender: ((CursorSyncPacket) -> Void)? {
        didSet {
            cursorSync.onSend = { [weak self] packet in
                self?.cursorSyncPacketSender?(packet)
            }
        }
    }

    /// True only between the core's connected event and session teardown.
    private var cursorSyncTransportReady = false

    /// Notes that the encrypted control connection is live. Cursor Sync's
    /// ownership packets have somewhere to go from here.
    public func cursorSyncTransportBecameReady() {
        cursorSyncTransportReady = true
    }

    /// Notes that the control connection is about to be stopped.
    public func cursorSyncTransportWillClose() {
        cursorSyncTransportReady = false
    }

    /// Switches between Caracal's edge handoff and ordinary pointer capture.
    /// Turning it off never releases the local capture; it only closes any
    /// host ownership generation that is currently open.
    public func setCursorSyncEnabled(_ enabled: Bool) {
        guard cursorSync.enabled != enabled else { return }
        // Turning Cursor Sync off is one of the ways `hostEdges` empties.
        defer { publishPointerPolicy() }
        if !enabled {
            let pending = pendingCursorCapture
            cancelCursorAcquireTimeout()
            pendingCursorCapture = nil
            cursorSync.releaseWindows()
            cursorSync.reset()
            pointerPipeline.resetRelativeMotionAsPosition()
            cursorSync.enabled = false
            if let pending, !pending.keepsCaptureActive {
                engage(at: pending.target)
            } else if isCapturing {
                beginLocalCursorCapture(at: nil)
            }
            return
        }
        cursorSync.enabled = true
    }

    /// Advanced Profiling: logs each input-latency spike (`INP-001`) and each
    /// Mission Control transition (`WIN-001`). Both stay out of an ordinary log.
    public var logsProfilingEvents = false

    /// Pointer translation used while capture is active.
    ///
    /// Changing between relative and absolute modes can also change whether
    /// the Mac cursor is detached. Absolute mode and Cursor Sync's normalized
    /// desktop path keep it associated; ordinary relative game input detaches
    /// it for raw deltas.
    ///
    /// This holds the *configured* choice. While the override chord has capture
    /// running the other mode the pipeline runs that instead, and this keeps
    /// the configured one for the way back.
    public var pointerConfiguration: PointerInputConfiguration {
        get { configuredPointer }
        set {
            configuredPointer = newValue
            applyPointerConfiguration()
        }
    }

    /// Whether the override chord is running the opposite pointer mode over the
    /// configured one, keeping the configured gestures and sensitivity.
    ///
    /// The chord goes to whichever mode is not configured, so it means
    /// force-absolute on a relative setup and force-relative on an absolute
    /// one. Forcing absolute every time would make it do nothing for anybody
    /// whose configured mode is already absolute.
    public private(set) var isPointerModeOverridden = false

    /// Called when the override chord toggles, with the mode now in force. The
    /// window uses it to say which pointer the user just got.
    public var onPointerModeOverrideChange: ((PointerMode) -> Void)?

    /// The mode actually driving the pipeline right now: the overridden one
    /// while the chord is on, the configured one otherwise.
    public var activePointerMode: PointerMode { pointerPipeline.configuration.pointerMode }

    /// Flips between the configured pointer mode and its opposite, and reports
    /// the mode now in force through ``onPointerModeOverrideChange``.
    public func togglePointerModeOverride() {
        isPointerModeOverridden.toggle()
        applyPointerConfiguration()
        onPointerModeOverrideChange?(activePointerMode)
    }

    private func applyPointerConfiguration() {
        // Both halves of the snapshot this can move: the transport, through the
        // pointer mode, and the sensitivity the sample path scales with.
        defer { publishPointerPolicy() }
        let effective = isPointerModeOverridden
            ? PointerInputConfiguration(sensitivity: configuredPointer.sensitivity,
                                        pointerMode: configuredPointer.pointerMode.opposite,
                                        gestureMapping: configuredPointer.gestureMapping)
            : configuredPointer
        let old = pointerPipeline.configuration
        // Host-side touch contacts do not survive the mapping changing under
        // them, so they are cancelled while the old mapping can still send it.
        if isCapturing, old.gestureMapping == .touch, effective.gestureMapping != .touch {
            _ = pointerPipeline.cancelAllTrackpadTouches()
        }
        pointerPipeline.configuration = effective
        pointerPipeline.reset()
        guard isCapturing, old.pointerMode != effective.pointerMode else { return }
        if effective.pointerMode == .relative,
           cursorSync.usesNormalizedDesktopMotion,
           let point = normalizedCursorPosition() ?? cursorSync.latestHostPosition {
            synchronizeCursorAbsolutely(atTopLeft: point)
        }
        beginLocalCursorCapture(at: nil)
    }

    /// The chords in force, already resolved for the host being streamed.
    ///
    /// The controller is handed the answer rather than the document: resolving
    /// global defaults against a host's overrides is a Settings concern, and an
    /// event handler that runs inside AppKit's dispatch has no business walking
    /// two dictionaries per keystroke.
    ///
    /// An action missing from this map has no chord and cannot fire.
    public var bindings: [InputActionID: KeyChord] = InputActionID.shippedDefaults

    /// Whether Command on its own should stop opening the Start menu.
    ///
    /// Windows opens it when the Windows key goes up with no key pressed in
    /// between, so holding the press back until another key arrives removes the
    /// Start menu and keeps every Win chord: Win-E, Win-R, Win-Shift-S.
    ///
    /// Both Command keys, not just the left one. macOS reports which modifier
    /// is down and not which side it was, and the protocol's key code for
    /// Command is `VK_LWIN` either way.
    public var suppressesStartMenu = false

    /// Whether macOS editing and navigation chords are translated into their
    /// Windows equivalents while input is captured.
    ///
    /// This is the input half of Caracal Clipboard. Turning that setting off
    /// leaves Command and Option behaving as ordinary Windows and Alt keys;
    /// Control-C, Control-V, and the rest still reach Windows through the
    /// normal key path.
    public var translatesEditingShortcuts = true

    /// `VK_LWIN`, which is what both Command keys send.
    private static let windowsKeyCode: Int16 = 0x5B

    /// `VK_LMENU`, which is what both Option keys send.
    private static let altKeyCode: Int16 = 0xA4

    /// `VK_CAPITAL`. A toggle rather than a held modifier: every transition is
    /// sent as a complete press, and it is never left down for anything to
    /// release. See ``handleFlagsChanged(_:)`` and ``displaceableModifiers``.
    private static let capsLockKeyCode: Int16 = 0x14

    /// `0xE8`, a virtual key Windows leaves unassigned. It has no scan code, so
    /// the host injects it as a bare virtual key that no application answers.
    /// See ``takeModifierAway(_:)``.
    private static let menuMaskKeyCode: Int16 = 0xE8

    /// Command or Option, whose press a translated chord may have to take back.
    ///
    /// Windows opens the Start menu when the Windows key goes up with nothing
    /// pressed in between, and it focuses the menu bar on a bare Alt. A chord
    /// Serval translates must not leave either behind: Option-Left becomes
    /// Control-Left, and the Alt under it has to come off the host first.
    ///
    /// Command's press is held back until something is pressed with it, so a
    /// translated chord can throw it away unsent. Holding it back costs no
    /// latency, because the Windows key only matters with another key.
    ///
    /// Option's press is sent at once, the way Control is. Games read a held
    /// Alt on its own: free look, showing item labels, a ping wheel. A chord
    /// that has to lift it sends ``menuMaskKeyCode`` in front of the release,
    /// so Windows sees a key between Alt's press and release and doesn't read
    /// it as a bare tap.
    struct WithheldModifier {
        /// Whether the press waits for another key, or is sent at once.
        let holdsPressBack: Bool

        /// What the host should be sent for one modifier change.
        enum Outcome {
            /// Nothing. The press is being held back, or its release belongs to
            /// a press that was thrown away.
            case absorb
            /// A complete down-and-up, for a modifier tapped on its own.
            case tap
            /// The ordinary press or release. The host already has this
            /// modifier, or is about to.
            case forward
        }

        /// The key code whose press is being held back, or nil.
        private var pending: Int16?
        /// Whether the press was taken back by a translated chord: thrown away
        /// unsent, or released behind the mask key.
        private var wasConsumed = false

        init(holdsPressBack: Bool) {
            self.holdsPressBack = holdsPressBack
        }

        /// Whether the host currently has this modifier down, as far as this
        /// state knows. False while a press is withheld or was consumed.
        var isOnTheHost: Bool { pending == nil && !wasConsumed }

        /// Folds one `flagsChanged` transition in and says what to send.
        mutating func receive(_ keyCode: Int16, pressed: Bool,
                              tapsOnBareRelease: Bool) -> Outcome {
            guard !pressed else {
                wasConsumed = false
                guard holdsPressBack else {
                    pending = nil
                    return .forward
                }
                pending = keyCode
                return .absorb
            }
            if pending != nil {
                // Let go without another remote key. Nothing was sent, so the
                // whole press and release is either one tap or nothing.
                pending = nil
                return tapsOnBareRelease ? .tap : .absorb
            }
            if wasConsumed {
                // A translated chord already took the press back. Send no
                // release either, or the host sees one with no press behind it.
                wasConsumed = false
                return .absorb
            }
            return .forward
        }

        /// Marks the press as taken back. Called when the key pressed with this
        /// modifier is one Serval translates rather than forwards, after
        /// ``takeModifierAway(_:)`` has released anything the host had down,
        /// and for a modifier that was already down when capture started, which
        /// the host never saw.
        mutating func consume() {
            pending = nil
            wasConsumed = true
        }

        /// Puts a thrown-away press back in hand, so the next ordinary key
        /// still gets the modifier it expects.
        mutating func rearm(_ keyCode: Int16) {
            guard wasConsumed else { return }
            wasConsumed = false
            pending = keyCode
        }

        /// Takes the held-back press to send it. Nil when there is none.
        mutating func flush() -> Int16? {
            defer {
                pending = nil
                wasConsumed = false
            }
            return pending
        }

        /// Forgets everything, for a capture that is ending.
        mutating func reset() {
            pending = nil
            wasConsumed = false
        }
    }

    /// The modifiers a translated chord may lift out of the way.
    ///
    /// Caps Lock is deliberately not one of them. It is a toggle rather than a
    /// held modifier: `downModifierKeyCodes` lists `VK_CAPITAL` whenever Caps
    /// Lock is on, and releasing and re-pressing it would not restore anything.
    /// It would flip the host's Caps Lock state, because Windows toggles on the
    /// press.
    private static let displaceableModifiers: Set<Int16> = [
        0xA0,  // VK_LSHIFT
        0xA2,  // VK_LCONTROL
        0xA4,  // VK_LMENU
        0x5B  // VK_LWIN
    ]

    /// Whether the monitor is installed. True for as long as a stream window is
    /// on screen, which is longer than capture lasts.
    private var isGuarding = false

    /// The stream's window, so this can tell "the user is in the stream" from
    /// "the user is in Settings". Weak: the window outlives nothing here and
    /// this must not keep it alive.
    public weak var window: NSWindow? {
        didSet {
            // The key-window observers are registered against one window
            // object, and ``beginGuarding()`` is a no-op once guarding has
            // started. A window handed over mid-session therefore kept the
            // old window's observers: opening Settings over the new one would
            // not have released the pointer.
            guard isGuarding, window !== oldValue else { return }
            observeStreamWindow()
        }
    }

    /// Whether events arriving right now belong to the stream.
    ///
    /// Without this check the guard would swallow keystrokes meant for the
    /// Settings window, and re-engaging capture on app activation would grab
    /// the pointer while the user was typing into a text field.
    private var streamWindowIsKey: Bool {
        if let streamWindowIsKeyOverride {
            return streamWindowIsKeyOverride()
        }
        // Resolved live rather than from the stored reference. SwiftUI can move
        // a view to a different `NSWindow`, and a stale reference here fails
        // open: every event passes through, so Escape reaches AppKit and leaves
        // fullscreen and every other key beeps, which is exactly the pair of
        // symptoms this guard exists to prevent.
        guard let current = windowProvider?() ?? window else {
            // No window known yet. Claim the event if a stream window is being
            // guarded, which is the whole time one is on screen.
            //
            // This used to answer `isCapturing`, which fails open in the state
            // that matters most: pointer released, stream still up, no window
            // reference. Every key then runs off the end of the responder chain
            // and beeps, and Escape reaches AppKit and drops out of fullscreen,
            // which is the pair of symptoms this guard exists to prevent.
            // Before guarding starts there is no stream window and nothing to
            // claim, so the answer there is still no.
            return isGuarding
        }
        return current.isKeyWindow
    }

    /// Answers with the window hosting the stream view right now.
    ///
    /// Set by the window that owns this controller. Preferred over ``window``
    /// because it cannot go stale.
    public var windowProvider: (() -> NSWindow?)?

    /// The streamed viewport in AppKit's global, bottom-left coordinate space.
    /// Foreground re-entry only captures when the Mac pointer is already over
    /// this rectangle. This keeps Cmd-Tab from hiding a pointer that is sitting
    /// on another Mac window.
    public var cursorCaptureViewportProvider: (() -> CGRect?)? {
        didSet { motionViewport = nil }
    }

    /// Decides whether a cursor may leave through one mapped viewport edge.
    /// Nil permits every edge, which is the ordinary windowed behavior. The
    /// app supplies a display-alignment gate while its custom fullscreen mode
    /// is active.
    public var cursorEdgeHandoffAllowed: ((CursorSyncEdge, CGPoint) -> Bool)?

    /// Escape's virtual key code. Named because the number appears in two
    /// places and means nothing on sight.
    private static let escapeKeyCode: UInt16 = 53

    /// F, as in Globe-F for Enter and Exit Full Screen.
    ///
    /// Claimed for the stream's dedicated fullscreen toggle, even mid-game.
    /// Escape goes to the host by design, so this is the way out that capture
    /// must always preserve.
    private static let fullscreenKeyCode: UInt16 = 3

    /// D, as in Shift-Command-D to toggle the stats overlay during capture.
    private static let statsOverlayKeyCode: UInt16 = 0x02

    /// M, as in Shift-Command-M to toggle outgoing microphone capture.
    private static let microphoneKeyCode: UInt16 = 0x2E

    /// Tab, whose Command chord belongs to the macOS application switcher.
    private static let tabKeyCode: UInt16 = 0x30

    /// Physical F1 through F20 keys. Without Globe/Fn these keep their macOS
    /// actions (brightness, Mission Control, media); with it they are raw
    /// function keys for Windows.
    private static let functionRowKeyCodes: Set<UInt16> = [
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D,
        0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A
    ]

    /// Whether a stream is actually running, which is the only state in which
    /// the held actions are worth intercepting.
    ///
    /// Asked at event time rather than cached. A cached copy has to be pushed
    /// from wherever the phase changes, and the `@Observable` macro rewrites
    /// stored properties into computed ones, which is not a place to be relying
    /// on a `didSet` firing. The window reference was stale for the same kind
    /// of reason.
    public var isStreamingProvider: (() -> Bool)?

    private var isStreaming: Bool { isStreamingProvider?() ?? false }

    /// Reports a held chord being pressed, with the key it arrived on.
    ///
    /// Fired once, on the way down, and never again for the same press. The app
    /// takes it from there: it decides how long the hold has to last and waits
    /// the key out itself, against the window server's key state rather than
    /// against events this monitor may never be sent. That is why nothing here
    /// tracks a release any more.
    public var onHeldAction: ((InputActionID, UInt16) -> Void)?

    /// Asks the dedicated stream window to enter or leave fullscreen.
    public var onFullscreenToggle: (() -> Void)?

    /// Toggles the live statistics overlay (`Cmd+Shift+D`).
    public var onStatsOverlayToggle: (() -> Void)?

    /// Toggles outgoing microphone capture (`Cmd+Shift+M`).
    public var onMicrophoneToggle: (() -> Void)?

    /// Called whenever ``isCapturing`` changes, including when the escape chord
    /// or app deactivation releases capture on their own. The window uses this
    /// to show or hide whatever tells the user how to get their cursor back.
    public var onCaptureChange: ((Bool) -> Void)?

    /// Asks the app to begin a pointer-only hover acquisition.
    /// The entrance latch below guarantees one request until the pointer leaves.
    public var onHoverCaptureRequest: (() -> Void)?

    /// Asks the clipboard coordinator whether a captured paste chord can go to
    /// Windows right now.
    ///
    /// Nil when no clipboard coordinator is running. Called from inside
    /// AppKit's event dispatch on the main actor, where the coordinator already
    /// lives, so it costs one property read and no hop. Ordinary keys never
    /// reach it.
    public var clipboardPasteDecision: (() -> ClipboardPasteDecision)?

    /// A click during pointer-only hover capture asks the app to turn that
    /// session into ordinary focused capture.
    public var onBackgroundCapturePromotionRequest: (() -> Void)?

    public init() {
        sendKeyboardEvent = { keyCode, action, modifiers in
            _ = LiSendKeyboardEvent(keyCode, action, modifiers)
        }
        sendMouseButtonEvent = { action, button in
            _ = LiSendMouseButtonEvent(action, button)
        }
        currentModifierFlags = {
            NSEvent.modifierFlags
        }
        cursor = CursorCapture()
        systemShortcuts = SystemShortcutCapture()
        expose = MissionControlWatch()
        mouseCoalescing = SystemMouseCoalescing()
        motionRouter = PointerMotionRouter()
        cursorTargetOverride = nil
        streamWindowIsKeyOverride = nil
        observeCursorSyncOwnership()
    }

    init(
        sendKeyboardEvent: @escaping (Int16, CChar, CChar) -> Void,
        sendMouseButtonEvent: @escaping (CChar, Int32) -> Void = { _, _ in },
        currentModifierFlags: @escaping () -> NSEvent.ModifierFlags = { [] },
        cursor: any CursorCapturing = NoopCursorCapture(),
        systemShortcuts: any SystemShortcutCapturing = NoopSystemShortcutCapture(),
        expose: any ExposeWatching = NoopExposeWatch(),
        mouseCoalescing: any MouseCoalescingSwitching = DetachedMouseCoalescing(),
        pointerSink: any PointerEventSink = MoonlightPointerEventSink(),
        cursorTarget: (() -> CursorCaptureTarget?)? = nil,
        streamWindowIsKey: (() -> Bool)? = nil
    ) {
        self.sendKeyboardEvent = sendKeyboardEvent
        self.sendMouseButtonEvent = sendMouseButtonEvent
        self.currentModifierFlags = currentModifierFlags
        self.cursor = cursor
        self.systemShortcuts = systemShortcuts
        self.expose = expose
        self.mouseCoalescing = mouseCoalescing
        pointerPipeline = PointerInputPipeline(sink: pointerSink)
        // The same sink the pipeline uses. Ordinary relative motion is one
        // stream of packets whichever side of the handover sends it, so a test
        // that swaps the sink has to see both halves of it.
        motionRouter = PointerMotionRouter(sink: pointerSink)
        cursorTargetOverride = cursorTarget
        streamWindowIsKeyOverride = streamWindowIsKey
        cursorSync.onSend = { [weak self] packet in
            self?.cursorSyncPacketSender?(packet)
        }
        observeCursorSyncOwnership()
    }

    /// Republishes the motion policy whenever Cursor Sync ownership moves.
    ///
    /// Every production path into the coordinator already runs through a method
    /// here that publishes on its way out. This is the backstop that makes the
    /// guarantee independent of that: ownership and the generation riding with
    /// it are half the snapshot, and ``cursorSync`` is public, so the policy is
    /// republished because the coordinator said ownership moved rather than
    /// because a call site remembered to.
    private func observeCursorSyncOwnership() {
        cursorSync.onOwnershipChange = { [weak self] in
            self?.publishPointerPolicy()
        }
    }

    deinit {
        // Ordering matters: the cursor is restored synchronously, on whatever
        // thread let go of the last reference, because leaving the mouse
        // disassociated is the one failure here the user cannot undo without
        // logging out. Removing the event monitors is main-thread work and can
        // wait for the hop.
        systemShortcuts.release()
        cursor.release()
        hooks.removeFromMainThread()
    }

    /// Takes over input and starts forwarding events to the host. The Mac
    /// cursor is hidden in both modes. Ordinary relative game input
    /// disassociates it from the mouse; absolute and normalized desktop input
    /// leave it moving as the local position source.
    ///
    /// The modifier state is seeded from the modifiers held right now, so a
    /// Shift that was down before capture began is not reported to the host as
    /// a fresh press when it is let go.
    public func startCapture() {
        if let localPosition = normalizedCursorPosition() {
            startCapture(at: nil,
                         synchronizedAt: localPosition,
                         refreshesFromLocalCursor: true)
            return
        }

        // The stream can become ready while the pointer is still over the
        // browser or another display. Falling straight into local relative
        // capture here skips Cursor Sync ownership entirely, so the Windows
        // cursor reaches its desktop edge but Caracal never sends an edge
        // handoff. Later focus changes appeared to fix it only because those
        // captures happened with the pointer inside the finished viewport.
        //
        // A live Caracal session must acquire from an absolute point even when
        // there is no local point to sample. Preserve the host's newest native
        // position when it has one; otherwise the first session has one
        // deterministic safe point at the centre. Ordinary cursor capture and
        // test controllers with no host sender retain the old local path.
        guard cursorSync.enabled, cursorSyncPacketSender != nil else {
            startCapture(at: nil, synchronizedAt: nil)
            return
        }

        let point: CGPoint
        let source: String
        if let hostPosition = cursorSync.latestHostPosition {
            point = hostPosition
            source = "host"
        } else {
            point = CGPoint(x: 0.5, y: 0.5)
            source = "centre"
        }
        cursorSync.note("nonlocal-acquire source=\(source) x=\(point.x) y=\(point.y) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero))")
        startCapture(at: cursorCaptureTarget(atTopLeft: point),
                     synchronizedAt: point)
    }

    /// Starts pointer capture from the active-always hover surface without
    /// requiring the stream window to become key. Mouse events are claimed for
    /// this capture; keyboard events continue to follow normal macOS focus.
    public func startCaptureFromHover() {
        guard !isCapturing, pendingCursorCapture == nil else { return }
        // ``updatePointerHover(inside:streamIsFrontmost:)`` has already gated
        // this; the repeat catches the pointer moving off the video between
        // that event and this call. A hover entrance means the pointer is on
        // the picture, so the non-local fallbacks ``startCapture()`` would
        // otherwise reach for — the host's latest position, or the video
        // centre — are answers to a question this entrance is not asking.
        guard pointerIsClearOfViewportSeam() else { return }
        capturesPointerWithoutKeyWindow = true
        NSCursor.setHiddenUntilMouseMoves(true)
        startCapture()
    }

    /// A visible Mac cursor inside the video is the freshest position source:
    /// the user has deliberately moved it since Windows released ownership.
    /// Only an outside-window keyboard reacquire restores the tracked Windows
    /// point and parks the hidden Mac cursor there for safe hit-testing.
    private func startCaptureFromKeyboard() {
        if let localPosition = normalizedCursorPosition() {
            cursorSync.note("keyboard-acquire source=local x=\(localPosition.x) y=\(localPosition.y) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero))")
            startCapture(at: nil,
                         synchronizedAt: localPosition,
                         refreshesFromLocalCursor: true)
            return
        }

        if cursorSync.enabled, let hostPosition = cursorSync.latestHostPosition {
            cursorSync.note("keyboard-acquire source=host x=\(hostPosition.x) y=\(hostPosition.y) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero))")
            startCapture(at: cursorCaptureTarget(atTopLeft: hostPosition),
                         synchronizedAt: hostPosition)
            return
        }

        // Ordinary capture has no Windows position to restore when the Mac
        // cursor is outside the video. Leave it released for a click.
        if !cursorSync.enabled {
            cursorSync.note("keyboard-acquire blocked: ordinary cursor outside viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero)) mac=\(NSStringFromPoint(macPointerLocation))")
            return
        }

        let centre = CGPoint(x: 0.5, y: 0.5)
        let target = cursorCaptureTarget(atTopLeft: centre)
        cursorSync.note("keyboard-acquire source=centre viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero))")
        startCapture(at: target,
                     synchronizedAt: target == nil ? normalizedCursorPosition()
                                                   : centre)
    }

    private func startCapture(at target: CursorCaptureTarget?,
                              synchronizedAt point: CGPoint?,
                              refreshesFromLocalCursor: Bool = false) {
        guard !isCapturing, pendingCursorCapture == nil else { return }
        beginGuarding()
        if cursorSync.enabled, cursorSyncPacketSender != nil, let point {
            cursorSync.note("acquire-map mode=\(activePointerMode.rawValue) mac=\(NSStringFromPoint(macPointerLocation)) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero))")
            cursorSync.beginWindows(atTopLeft: point)
            pendingCursorCapture = PendingCursorCapture(target: target,
                                                        point: point,
                                                        refreshesFromLocalCursor: refreshesFromLocalCursor,
                                                        keepsCaptureActive: false)
            startCursorAcquireTimeout()
            // An acquire is now in flight, which suspends the sample path until
            // the host answers or the timeout below gives up on it.
            publishPointerPolicy()
            return
        }
        engage(at: target)
    }

    /// Captures anyway when the host never acknowledges the acquire.
    ///
    /// The acknowledgement is not guaranteed to arrive. Caracal answers only
    /// after `cursor_sync_state` succeeds, and that returns nothing whenever
    /// `GetCursorPos` fails, which is every lock screen, UAC prompt, and
    /// session switch. Without a bound, one lost acknowledgement left
    /// ``pendingCursorCapture`` set, and the guard at the top of
    /// ``startCapture()`` tests that flag, so clicking the video did nothing
    /// for the rest of the session.
    ///
    /// The fallback closes the ownership generation and continues with the
    /// configured ordinary input path. Without a host state report, sending an
    /// absolute seed could move a hidden game cursor or a protected desktop.
    ///
    /// It closes that generation *on the wire*, not just locally. An
    /// unacknowledged acquire is not an unreceived one: the host answers only
    /// after `cursor_sync_state` succeeds, so it can take ownership and still
    /// leave this client waiting. Resetting silently left the host owning a
    /// generation no release would ever arrive for, and a late acknowledgement
    /// could not repair it either: acknowledging requires the placing state
    /// this abandons, so the answer arrives and is dropped.
    private func startCursorAcquireTimeout() {
        cursorAcquireTimeout?.cancel()
        cursorAcquireTimeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.cursorAcquireTimeoutMilliseconds))
            guard !Task.isCancelled, let self,
                  let pending = pendingCursorCapture else { return }
            cursorAcquireTimeout = nil
            pendingCursorCapture = nil
            // `releaseWindows()`, not `reset()`: it sends the release the host
            // needs and keeps the latest host position for the next
            // acquisition, exactly as an ordinary release does.
            cursorSync.releaseWindows()
            pointerPipeline.resetRelativeMotionAsPosition()
            // The acquire is no longer in flight, and the release above closed
            // the generation. Published before either branch below, so a
            // controller whose stream ended still leaves a truthful snapshot.
            publishPointerPolicy()
            // The host going away is one of the ways an acquire goes
            // unanswered, and by the time this fires the stream can already be
            // over. Taking the pointer on behalf of a session that has ended is
            // how the cursor ended up hidden over the reconnect card.
            guard isGuarding else {
                ServalLog.event(.cursorAcquireUnacknowledged, "cursor sync acquire went unacknowledged after the stream ended; pointer left alone")
                return
            }
            ServalLog.event(.cursorAcquireUnacknowledged, "cursor sync acquire went unacknowledged; continued with ordinary input")
            if !pending.keepsCaptureActive {
                engage(at: pending.target)
            } else {
                beginLocalCursorCapture(at: nil)
                replayMotionDeferredDuringBlockedEdgeReacquire(pending)
            }
        }
    }

    private func cancelCursorAcquireTimeout() {
        cursorAcquireTimeout?.cancel()
        cursorAcquireTimeout = nil
    }

    /// Long enough that an acknowledgement crossing a slow link still wins, and
    /// short enough that a host which will never answer does not read as a
    /// click that did nothing. The host samples every 16 ms and sends the
    /// acknowledgement reliably.
    private static let cursorAcquireTimeoutMilliseconds = 400

    /// Delivers a host-originated Cursor Sync packet. Position reports update
    /// counters and game policy, and can hand the pointer back when its mapped
    /// Mac position is covered by another window. Acknowledgements and edge
    /// events perform the other cursor-state transitions.
    public func receiveCursorSyncPacket(_ packet: CursorSyncPacket) {
        // Every kind handled below moves something the snapshot carries: a
        // position report moves the pinned edges, an acknowledgement or an edge
        // moves ownership and the generation with it.
        defer {
            // A refusal is the gate's answer about one edge & one seam point,
            // & the seam point comes from the host position. It stands until
            // that position or the ownership it was reported under changes.
            // Cleared on every report, 60 times a second, the sample path
            // would raise the same crossing again after each one & hold
            // motion back until the main actor refused it again.
            if !refusedHandoffEdges.isEmpty,
               cursorSync.latestHostPosition != refusedHandoffPosition
                || cursorSync.ownershipGeneration != refusedHandoffGeneration {
                refusedHandoffEdges = []
            }
            publishPointerPolicy()
        }
        switch packet.kind {
        case .capabilities:
            let usedNormalizedMotion = usesCursorSynchronizedRelativeMotion
            guard cursorSync.receiveHostCapabilities(packet) else { return }
            reconcileCursorSyncMotionChange(
                previouslyUsedNormalizedMotion: usedNormalizedMotion)
        case .position:
            let usedNormalizedMotion = usesCursorSynchronizedRelativeMotion
            guard cursorSync.receiveHostPosition(packet) else { return }
            reconcileCursorSyncMotionChange(
                previouslyUsedNormalizedMotion: usedNormalizedMotion)
            releaseIfHostCursorIsCovered(packet)
        case .acquireAck:
            if packet.flags & CursorSyncFlags.hostDisabled != 0 {
                guard cursorSync.declineWindows(generation: packet.generation),
                      let pending = pendingCursorCapture else { return }
                cancelCursorAcquireTimeout()
                pendingCursorCapture = nil
                pointerPipeline.resetRelativeMotionAsPosition()
                if !pending.keepsCaptureActive {
                    engage(at: pending.target)
                } else {
                    beginLocalCursorCapture(at: nil)
                    replayMotionDeferredDuringBlockedEdgeReacquire(pending)
                }
                return
            }
            guard cursorSync.acknowledgeWindows(packet),
                  let pending = pendingCursorCapture else { return }
            cancelCursorAcquireTimeout()
            pendingCursorCapture = nil
            let point = resolvedPoint(for: pending)
            if activePointerMode == .absolute
                || usesCursorSynchronizedRelativeMotion {
                if pending.reusesNormalizedVirtualCursor,
                   usesCursorSynchronizedRelativeMotion {
                    resumeNormalizedCursorAfterBlockedEdge(atTopLeft: point)
                } else {
                    synchronizeCursorAbsolutely(atTopLeft: point)
                }
            } else {
                pointerPipeline.resetRelativeMotionAsPosition()
            }
            if !pending.keepsCaptureActive {
                engage(at: pending.target)
            } else {
                let target = usesCursorSynchronizedRelativeMotion
                    ? cursorCaptureTarget(atTopLeft: point)
                    : nil
                beginLocalCursorCapture(at: target)
                replayMotionDeferredDuringBlockedEdgeReacquire(pending)
            }
        case .edge:
            guard isCapturing else { return }
            // If normalized motion produced this edge, Moonlight's virtual
            // cursor already sits at the reported endpoint. Preserve that fact
            // across a layout-gated reacquire instead of sending the same host
            // position again after the acknowledgement.
            let reusesNormalizedVirtualCursor =
                usesCursorSynchronizedRelativeMotion
            // Read before `receiveHostEdge` discards it below. A layout-gated
            // edge needs it, and by then it is gone.
            let clientPoint = cursorSync.clientCursorPosition
            let normalizedPoint = CGPoint(
                x: CGFloat(packet.x) / 65_535,
                y: CGFloat(packet.y) / 65_535)
            let edgePoint = edgeCursorScreenPoint(
                packet.edge,
                atTopLeft: normalizedPoint)
            guard let edgePoint else { return }
            guard cursorSync.receiveHostEdge(packet) else { return }
            guard cursorHandoffIsAllowed(through: packet.edge,
                                         at: edgePoint) else {
                // Caracal has already closed the old ownership generation.
                // Reacquire immediately so a Mac display edge that blocks the
                // handoff cannot strand Serval in a locally captured/host-
                // released split state.
                // Reacquire where this client already has the cursor, not where
                // Caracal last sampled it. The acquire is not bookkeeping on
                // the host: `finish_cursor_sync_acquire` calls `SetCursorPos`
                // to the point it carries, so a stale point physically moves
                // the Windows cursor, and the next normalized delta, advancing
                // from a virtual cursor that nothing moved, drags it back.
                // Caracal samples at 60 Hz while a hand on a 1 kHz mouse
                // produces hundreds of events a second, so its edge report is
                // routinely two dozen events old. One measured report named
                // native x=983 for a cursor the client had already taken to
                // x=1043, and the top edge jumped 60 pixels left and back. The
                // client accumulator is current to the last event and is what
                // put the cursor there, so acquiring at it makes the host's
                // placement a no-op. Ordinary relative input has no such
                // accumulator; there the host's report is the only point there
                // is.
                let reacquirePoint = reusesNormalizedVirtualCursor
                    ? (clientPoint ?? normalizedPoint)
                    : normalizedPoint
                cursorSync.note("edge-reacquire edge=\(packet.edge.rawValue) x=\(packet.x) y=\(packet.y) at=(\(reacquirePoint.x),\(reacquirePoint.y)) host=\(clientPoint == nil ? "only" : "stale")")
                cursorSync.beginWindows(atTopLeft: reacquirePoint)
                pendingCursorCapture = PendingCursorCapture(
                    target: nil,
                    point: reacquirePoint,
                    refreshesFromLocalCursor: false,
                    keepsCaptureActive: true,
                    reusesNormalizedVirtualCursor:
                        reusesNormalizedVirtualCursor)
                startCursorAcquireTimeout()
                return
            }
            // Absolute mode's associated Mac cursor already sits at a fresher
            // local position than this 60 Hz host sample; reveal it in place.
            // Both relative transports park a disassociated hidden cursor, so
            // they warp to the host-reported crossing before the reveal.
            let target = activePointerMode == .absolute ? nil : edgePoint
            cursorSync.note("edge-map mode=\(activePointerMode.rawValue) x=\(packet.x) y=\(packet.y) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero)) target=\(target.map { NSStringFromPoint($0) } ?? "local")")
            release(cursorAt: target)
        case .acquire, .release:
            break
        }
    }

    /// Sends indirect trackpad contacts when native-touch mapping is selected.
    @discardableResult
    public func handleTrackpadTouches(
        _ samples: [TrackpadTouchSample]
    ) -> NativeTouchDeliveryResult? {
        guard isCapturing else { return nil }
        return pointerPipeline.handleTrackpadTouches(samples)
    }

    /// Clears all host-side indirect contacts on focus loss and teardown.
    @discardableResult
    public func cancelAllTrackpadTouches() -> NativeTouchDeliveryResult? {
        guard isCapturing else { return nil }
        return pointerPipeline.cancelAllTrackpadTouches()
    }

    /// Installs the event monitor for as long as the stream window is on
    /// screen, whether or not the pointer is captured.
    ///
    /// This used to be part of `engage()`, so the monitor existed only while
    /// capturing. Every gap in capture was therefore a gap in which the stream
    /// window had no defence at all: Escape reached AppKit and dropped out of
    /// fullscreen, the release chord typed its own letter into whatever held
    /// focus, and every other key reached no responder and made the Mac beep.
    /// The window needs guarding for its whole life; capture is a state within
    /// that.
    public func beginGuarding() {
        guard !isGuarding else { return }
        isGuarding = true
        hooks.install(monitorHandler: { [weak self] event in
            // `self?.handle(event) ?? event` is a trap. Swift flattens optional
            // chaining, so that expression has type `NSEvent?`, not
            // `NSEvent??`: the nil that means "swallow this event" is
            // indistinguishable from the nil that means "self is gone", and
            // `??` hands the event back to AppKit. Every `return nil` below
            // would be undone right here: Escape would leave fullscreen, every
            // key would beep, and Command-Q would quit instantly, while the
            // decision log reported that the event had been claimed.
            guard let self else { return event }
            return self.handleLocalEvent(event)
        }, deactivationHandler: { [weak self] in
            // Leaving the app is a deliberate exit, not the Exposé detour, so
            // the automatic way back is dropped with the pointer.
            self?.releasedForExpose = false
            self?.missionControlIsShowing = false
            self?.expose.stop()
            self?.release()
        }, activationHandler: { [weak self] in
            self?.captureOnForeground()
        })
        observeStreamWindow()
    }

    /// Watches the stream window stop and start being key.
    ///
    /// Switching between windows of this app never deactivates it, so without
    /// this the pointer stayed captured over the Settings window and swallowed
    /// everything typed into it.
    private func observeStreamWindow() {
        guard let window else {
            hooks.removeWindowObservers()
            return
        }
        hooks.observeWindow(window, resignKey: { [weak self] in
            self?.release()
        }, becomeKey: { [weak self] in
            self?.captureOnForeground()
        }, geometryChanged: { [weak self] in
            self?.streamWindowGeometryChanged()
        })
    }

    /// Takes the pointer when Serval comes to the front, which is what
    /// Command-Tabbing back into a game is asking for.
    ///
    /// Capture used to be left for a click in the video, so that clicking the
    /// title bar to drag the window could not grab the pointer mid-drag. That
    /// is still the rule for a click; it was never the right rule for the ways
    /// in that involve no click at all. So the two are told apart by whether a
    /// mouse button is down at the moment the app comes forward: Command-Tab
    /// and the app switcher have none, a title-bar drag has one, and a click in
    /// the video captures through ``startCapture()`` on its way down anyway.
    ///
    /// App activation and the stream window becoming key can arrive in either
    /// order. Both call this method, so the first sees an incomplete state and
    /// the second takes the pointer immediately. There is no timer between
    /// returning to Serval and locking the mouse.
    func captureOnForeground() {
        // Mission Control can emit window-key and application-activation
        // notifications while its shield is still onscreen. The watch owns
        // that release until it observes the shield disappear; an ordinary
        // focus callback must not consume the token and hide the cursor under
        // Mission Control. Doing so also let the window server reveal a cursor
        // our local state still considered hidden, leaving both cursors up.
        guard !isCapturing, !releasedForExpose, !missionControlIsShowing else { return }
        // A mouse button down means a click brought the app forward: the title
        // bar being dragged, most likely, and grabbing the pointer out of a
        // drag is what kept capture click-only in the first place. A click in
        // the video captures on its own way down, through `startCapture()`.
        guard windowServerPressedMouseButtons == 0 else { return }
        guard isGuarding, isStreaming, NSApp.isActive, streamWindowIsKey else { return }
        // Returning to Serval with the pointer outside the streamed viewport
        // leaves macOS in charge. Hiding/disassociating it here makes the next
        // click use whatever stale Windows position the host still has.
        if let viewport = cursorCaptureViewportProvider?(),
           !viewport.insetBy(dx: -1, dy: -1).contains(macPointerLocation) {
            return
        }
        // Coming back to Serval with the pointer resting on the title bar is
        // not a request to play; it is usually the click that brought the app
        // forward, which the pressed-button check above has already let past
        // when the button is up again.
        if pointerIsInTitleBarBand() { return }
        startCapture()
    }

    /// Tracks one geometric entrance into the stream surface. Caracal Cursor
    /// can request capture once during that entrance, when the stream becomes
    /// the frontmost click target. Releasing capture while still inside does
    /// not re-arm it; leaving the surface does.
    ///
    /// The return value lets the AppKit tracking view stop forwarding
    /// high-rate mouse-moved events after this entrance has been consumed. A
    /// hover capture is the exception: it holds the user's own pointer rather
    /// than a parked one, so this keeps asking to be told where that pointer
    /// is for as long as it is held. Every answer is already a cached
    /// frontmost probe, which is what ``VideoLayerView`` consults for the
    /// cursor shape on the same events.
    @discardableResult
    public func updatePointerHover(inside: Bool,
                                   streamIsFrontmost: Bool) -> Bool {
        guard inside else {
            pointerIsInsideStream = false
            hoverCaptureConsumed = false
            // The pointer this capture holds is the visible Mac cursor, and it
            // has just left the video. Nothing else ends the capture: the
            // occlusion probe watches where the *host* cursor maps to, and a
            // host cursor stops moving the moment AppKit stops delivering
            // motion, so it never reads as covered.
            releaseBackgroundHoverCapture(reason: "left-surface")
            return false
        }

        if !pointerIsInsideStream {
            pointerIsInsideStream = true
            hoverCaptureConsumed = isCapturing || pendingCursorCapture != nil
        }
        if !streamIsFrontmost {
            // Inside the video but behind something else. Same handover as
            // leaving, for a window that covers the pointer without the
            // pointer crossing the video's own bounds.
            releaseBackgroundHoverCapture(reason: "covered-surface")
        }
        guard !hoverCaptureConsumed else {
            return !capturesPointerWithoutKeyWindow
        }
        guard streamIsFrontmost else { return false }
        // The title bar's own band is a way to the window, not a capture
        // surface. Deliberately not consumed: this is the band the pointer
        // crosses on the way in from above, and moving down out of it captures
        // as any other entrance would.
        guard !pointerIsInTitleBarBand() else { return false }
        // Nor is the video's own outer seam, for the reasons
        // ``pointerIsClearOfViewportSeam()`` gives. Deliberately not consumed,
        // exactly as the band above is not: moving inward off the seam is the
        // entrance, and it has not happened yet.
        guard pointerIsClearOfViewportSeam() else { return false }
        // This entrance is spent whether the feature is enabled or a mouse
        // button is held. Enabling it or finishing a titlebar drag must not grab
        // the pointer without a fresh leave and re-entry.
        hoverCaptureConsumed = true
        guard cursorSync.enabled,
              windowServerPressedMouseButtons == 0 else { return true }
        onHoverCaptureRequest?()
        return !capturesPointerWithoutKeyWindow
    }

    /// Hands the pointer back when a hover capture no longer has it.
    ///
    /// Only the background capture needs this. A focused capture parks the
    /// hidden Mac cursor inside the video and moves a virtual one, so the
    /// pointer cannot walk out from under it and
    /// ``releaseIfHostCursorIsCovered(_:)`` is what notices another window
    /// arriving over the virtual cursor. A hover capture holds the user's real
    /// cursor: it walks onto whatever they point at, AppKit stops delivering
    /// motion to this process the moment another app's window takes it, and
    /// the host cursor therefore freezes at the last point it was told about —
    /// a point that is still uncovered, so the occlusion probe never fires.
    /// Capture stayed on, the frozen host cursor resumed from its stale
    /// position when the pointer came back, and the two cursors were then
    /// offset by exactly the distance travelled in between.
    ///
    /// No warp: the cursor is already where the user put it, and this capture
    /// never moved it.
    private func releaseBackgroundHoverCapture(reason: String,
                                               whileButtonIsDown: Bool = false) {
        guard isCapturing || pendingCursorCapture != nil,
              capturesPointerWithoutKeyWindow,
              pressedMouseButtons.isEmpty,
              whileButtonIsDown || windowServerPressedMouseButtons == 0 else { return }
        cursorSync.note("hover-release reason=\(reason) mac=\(NSStringFromPoint(macPointerLocation)) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero))")
        release(keepingCursorInPlace: true)
        // The next entrance is a fresh one. Without this the tracking view's
        // own latch and this one both still read as consumed, and coming back
        // over the video would resume the old ownership instead of acquiring
        // a new one at the point the user re-entered from.
        hoverCaptureConsumed = false
    }

    /// Mission Control appearing or going away, from ``MissionControlWatch``.
    ///
    /// Coming up, the pointer goes back to the Mac: Exposé is a thing to point
    /// at, and a captured stream leaves the user pointing at nothing. Going
    /// away, capture returns if this is where they landed, so picking the
    /// stream's own window out of Mission Control puts them straight back in
    /// the game. Landing anywhere else deactivates the app, which clears the
    /// flag before this can fire.
    private func exposeDidChange(showing: Bool) {
        missionControlIsShowing = showing
        let currentWindow = windowProvider?() ?? window
        let appIsActive = NSApp?.isActive ?? false
        if logsProfilingEvents {
            ServalLog.event(
                .fullscreenState,
                "Mission Control \(showing ? "entered" : "exited"):"
                    + " capture=\(isCapturing) released=\(releasedForExpose)"
                    + " appActive=\(appIsActive) streamKey=\(streamWindowIsKey)"
                    + " windowVisible=\(currentWindow?.isVisible ?? false)"
                    + " style=\(currentWindow?.styleMask.rawValue ?? 0)")
        }
        guard showing else {
            guard releasedForExpose else {
                expose.stop()
                return
            }
            // Consume the token only on the matching shield disappearance;
            // noisy key/activation notifications emitted during the animation
            // are blocked while either Exposé flag is set.
            releasedForExpose = false
            guard windowServerPressedMouseButtons == 0,
                  isGuarding, isStreaming, appIsActive, streamWindowIsKey else { return }
            // Mission Control is a keyboard-like return: there is no video
            // click to establish a cursor position. Caracal Cursor uses the
            // latest native Windows position; ordinary capture only resumes
            // when the Mac pointer is already over the restored video.
            startCaptureFromKeyboard()
            return
        }
        guard isCapturing else { return }
        releasedForExpose = true
        release()
    }


    /// Removes the monitor and every observer. Called when the stream window
    /// goes away, not when capture is released.
    public func endGuarding() {
        releasedForExpose = false
        missionControlIsShowing = false
        pointerIsInsideStream = false
        hoverCaptureConsumed = false
        stopCapture()
        stopBackgroundPointerWatch()
        expose.stop()
        isGuarding = false
        hooks.remove()
        hooks.removeWindowObservers()
        window = nil
        // The provider goes with the window. A controller that has stopped
        // guarding must not still be able to answer "yes, that window is
        // mine": the provider outlives the stream by design, since it resolves
        // the window live, and a live answer from a dead session is how
        // Escape stayed swallowed after the browser came back.
        windowProvider = nil
        cursorCaptureViewportProvider = nil
        cursorCaptureTitleBarBandProvider = nil
        cursorEdgeHandoffAllowed = nil
        cancelCursorAcquireTimeout()
        pendingCursorCapture = nil
        cursorSync.reset()
        publishPointerPolicy()
    }

    /// The transport the host's own cursor state calls for, before a held mouse
    /// button has any say in it. Only the reconcile reads this: it is the target
    /// to move to, not what is running.
    private var hostStateAllowsNormalizedMotion: Bool {
        activePointerMode == .relative && cursorSync.usesNormalizedDesktopMotion
    }

    /// Whether Default pointer mode is currently using Cursor Sync's virtual
    /// desktop cursor instead of ordinary relative game input.
    ///
    /// A drag pins this to whatever was installed when the button went down, so
    /// the published policy, the sample path, and the local cursor capture all
    /// name the same transport for the whole gesture. Resuming normalized motion
    /// mid-drag would advance from a virtual absolute cursor that the ordinary
    /// relative deltas sent during the drag never moved.
    private var usesCursorSynchronizedRelativeMotion: Bool {
        deferredMotionPathTransport ?? hostStateAllowsNormalizedMotion
    }

    /// Network pointer transport and local cursor capture are separate choices.
    /// Only absolute mode keeps the hidden cursor associated: its position is
    /// the input. Both relative transports disassociate, normalized desktop
    /// motion included. An associated cursor's mouse events ride the
    /// WindowServer's cursor-update pipeline, which batches delivery at the
    /// fullscreen surface's presentation rate rather than the event clock: the
    /// session tapes showed an 8.4 ms median and a worst pinned at one 60 Hz
    /// frame, against 2.2/4.4 ms disassociated on the same display. Handoffs
    /// warp the still-hidden cursor to the crossing point before revealing, so
    /// association bought nothing the warp does not.
    private var localCursorAssociation: CursorCaptureAssociation {
        activePointerMode == .absolute ? .associated : .disassociated
    }

    // MARK: - Motion policy

    /// Hands the current policy to ``motionRouter``.
    ///
    /// Called from every place the answer can change: the pointer mode, the
    /// host's cursor state, capture starting or ending, a release running, a
    /// host position report landing, ownership moving, a mouse button going
    /// down or up, and sensitivity. It is one relaxed store, so calling it in a
    /// place that turns out not to have changed anything costs less than
    /// working out whether it did.
    private func publishPointerPolicy() {
        let policy = pointerPolicy()
        noteMotionLaw(under: policy)
        motionRouter.publish(policy)
        // The cached viewport is dropped with the policy rather than on its
        // own schedule. Every transition that can change which transport is
        // running, a capture, a resize, a fullscreen toggle, an ownership move,
        // already calls this, & the normalized branch on the sample path needs
        // a viewport that belongs to the same moment as the transport naming it.
        motionViewport = nil
        applyMouseCoalescing(under: policy)
    }

    // MARK: - Motion law

    /// The unit pointer motion goes out in, & who sends it.
    ///
    /// A switch between two of these in the middle of a movement changes how
    /// far the rest of that movement goes, so every switch inside one capture
    /// is logged with its reason (`INP-032`).
    enum MotionLaw: String, Sendable {
        /// Device counts from GameController, as the ordinary relative packet.
        case gameControllerCounts = "gamecontroller"
        /// Device counts from AppKit's events, as the same packet.
        case appKitCounts = "macos"
        /// macOS-accelerated points as a fraction of the viewport.
        case desktop = "desktop"
        /// The cursor's position.
        case absolute = "absolute"
    }

    nonisolated static func motionLaw(
        under policy: PointerMotionRouter.PolicySnapshot
    ) -> MotionLaw? {
        switch policy.transport {
        case .suspended: nil
        case .normalized: .desktop
        case .absolute: .absolute
        case .ordinary:
            policy.deltaSource == .gameController ? .gameControllerCounts : .appKitCounts
        }
    }

    /// Records what the policy about to be published does to the motion law.
    ///
    /// Two things hang on it. GameController starting or stopping as the
    /// sender moves the line between the samples it owes the host & the
    /// ones AppKit owes (see ``GameControllerSilence``), & that line has to
    /// be drawn before the router sees the new policy. And a switch from one
    /// law to another inside a capture gets its log line here, which is the
    /// one place every cause of a switch passes through.
    private func noteMotionLaw(under policy: PointerMotionRouter.PolicySnapshot) {
        let law = Self.motionLaw(under: policy)
        let gameControllerSends = law == .gameControllerCounts
        if gameControllerSends != gameControllerSendsMotion {
            gameControllerSendsMotion = gameControllerSends
            if gameControllerSends {
                // Only a handover inside a capture leaves AppKit owing
                // anything. Before the first law of a capture nothing was
                // being sent, & movement from then isn't the host's.
                if installedMotionLaw != nil {
                    gameControllerSilence.gameControllerTookOver(at: uptime)
                }
            } else if let activity = gameControllerActivity {
                gameControllerSilence.gameControllerStopped(
                    lastDeltaAt: activity.lastDeltaAt)
            }
        }
        // Read by the line below & by nothing after this publish.
        defer {
            pendingSourceFlip = nil
            motionSwitchHeldFor = nil
        }
        guard let law, law != installedMotionLaw else { return }
        if let previous = installedMotionLaw {
            logMotionSwitch(from: previous, to: law)
        }
        installedMotionLaw = law
    }

    private func logMotionSwitch(from previous: MotionLaw, to law: MotionLaw) {
        let line = Self.motionSwitchLine(
            from: previous,
            to: law,
            reason: motionSwitchReason(from: previous, to: law),
            sinceMovement: lastRelativeMotionEventTime > 0
                ? uptime - lastRelativeMotionEventTime : nil,
            heldFor: motionSwitchHeldFor,
            flip: pendingSourceFlip)
        ServalLog.event(.pointerMotionSwitched, line)
        onMotionSwitchLogged?(line)
    }

    /// Why the law moved, read from the state that moved it.
    private func motionSwitchReason(from previous: MotionLaw,
                                    to law: MotionLaw) -> String {
        if law == .absolute || previous == .absolute { return "pointer-mode" }
        if law == .desktop { return "host-cursor-visible" }
        if previous == .desktop {
            guard cursorSync.enabled else { return "cursor-sync-off" }
            guard case .windows = cursorSync.ownership else { return "ownership" }
            guard let flags = cursorSync.latestHostFlags,
                  cursorSync.latestHostPositionIsCurrent else {
                return "host-cursor-unknown"
            }
            var states: [String] = []
            if flags & CursorSyncFlags.cursorHidden != 0 { states.append("hidden") }
            if flags & CursorSyncFlags.cursorClipped != 0 { states.append("clipped") }
            if flags & CursorSyncFlags.foregroundFullscreen != 0 { states.append("fullscreen") }
            if flags & CursorSyncFlags.handoffSuppressed != 0 { states.append("suppressed") }
            if flags & CursorSyncFlags.hostDisabled != 0 { states.append("disabled") }
            return states.isEmpty ? "host-cursor-restricted"
                                  : "host-cursor-" + states.joined(separator: "+")
        }
        if pendingSourceFlip != nil {
            return law == .appKitCounts ? "gamecontroller-silent"
                                        : "gamecontroller-delivering"
        }
        return "mouse-list"
    }

    /// One `INP-032` line. Pure, so a test can pin the text a log reader
    /// greps for.
    nonisolated static func motionSwitchLine(
        from previous: MotionLaw,
        to law: MotionLaw,
        reason: String,
        sinceMovement: TimeInterval?,
        heldFor: TimeInterval?,
        flip: GameControllerSilence.Flip?
    ) -> String {
        var line = "pointer motion \(previous.rawValue)->\(law.rawValue) reason=\(reason)"
        if let flip {
            line += String(format: " main-late-ms=%.1f gc-deltas=%d/%d macos-samples=%d span-ms=%.0f",
                           flip.mainLateness * 1_000,
                           flip.gameControllerDeltas,
                           flip.gameControllerDeltasInAll,
                           flip.appKitSamples,
                           flip.span * 1_000)
            if law == .appKitCounts {
                line += String(format: " carried=(%.0f,%.0f)", flip.carriedX, flip.carriedY)
            }
        }
        // Negative when a test's clock & its events disagree. Nothing to say.
        if let sinceMovement, sinceMovement >= 0 {
            line += String(format: " since-movement-ms=%.0f", sinceMovement * 1_000)
        }
        if let heldFor {
            line += String(format: " held-ms=%.0f", max(heldFor, 0) * 1_000)
        }
        return line
    }

    // MARK: - Mouse coalescing

    /// Whether AppKit may merge queued mouse motion under this policy.
    ///
    /// It may whenever AppKit's motion isn't going out as device counts.
    /// Measured on macOS 27, 50 synthetic mouse-moved events posted to a
    /// process that wasn't reading its queue: with coalescing on they arrived
    /// as one event whose `deltaX` & `deltaY` were the sum of all 50, stamped
    /// with the first one's time, at the last one's position. So the desktop
    /// transport loses no distance & absolute mode gets the newest position.
    ///
    /// The same event's unaccelerated movement was the last event's alone, not
    /// the sum. That's why coalescing stays off while AppKit is the source of
    /// ordinary relative motion: a game would get one report's counts for a
    /// whole burst.
    ///
    /// With coalescing off for every transport, an 8 kHz mouse puts 8,000
    /// events a second on the main thread in a game where GameController is
    /// the source & each of them is discarded.
    nonisolated static func coalescesMouseEvents(
        under policy: PointerMotionRouter.PolicySnapshot
    ) -> Bool {
        !(policy.transport == .ordinary && policy.deltaSource == .appKit)
    }

    /// Applies ``coalescesMouseEvents(under:)`` while capturing. The setting
    /// is process-wide, so it's written only when the answer changes.
    private func applyMouseCoalescing(under policy: PointerMotionRouter.PolicySnapshot) {
        guard isCapturing, mouseCoalescingBeforeCapture != nil else { return }
        // A suspected silence, or samples still owed across a handover, need
        // one event per device report for the same reason.
        let coalesces = Self.coalescesMouseEvents(under: policy)
            && !gameControllerSilence.needsEveryEvent
        guard coalesces != mouseCoalescingApplied else { return }
        mouseCoalescingApplied = coalesces
        mouseCoalescing.isEnabled = coalesces
    }

    /// The streamed viewport for the motion path, resolved once per change
    /// rather than once per event.
    ///
    /// The provider asks AppKit to convert the content view's bounds to the
    /// screen. Asked for every desktop & absolute sample, that would run at
    /// the mouse's report rate. The answer changes when the window moves, resizes,
    /// changes screen or enters or leaves fullscreen, when the provider is
    /// replaced, & when the policy is republished; each of those drops the
    /// cached one. The age bound is for a provider whose answer depends on
    /// something none of them announce.
    private func resolvedMotionViewport() -> CGRect? {
        let now = uptime
        if let cached = motionViewport,
           now >= cached.at, now - cached.at < Self.motionViewportLifetime {
            return cached.rect
        }
        let rect = cursorCaptureViewportProvider?()
        motionViewport = (rect, now)
        return rect
    }

    private static let motionViewportLifetime: TimeInterval = 0.5

    /// The stream window moved, resized, changed screen or changed fullscreen
    /// state. Both things computed from its geometry are asked again.
    private func streamWindowGeometryChanged() {
        motionViewport = nil
        guard !refusedHandoffEdges.isEmpty else { return }
        refusedHandoffEdges = []
        publishPointerPolicy()
    }

    /// Everything the sample path is allowed to know, computed from the state
    /// this actor owns.
    private func pointerPolicy() -> PointerMotionRouter.PolicySnapshot {
        let transport = pointerTransport
        return PointerMotionRouter.PolicySnapshot(
            transport: transport,
            deltaSource: authoritativeDeltaSource(for: transport),
            sensitivity: pointerPipeline.configuration.sensitivity,
            hostEdges: pinnedHostEdges,
            generation: cursorSync.ownershipGeneration)
    }

    /// Which motion transports the router acted under since the last call.
    /// See ``PointerMotionRouter/takeTransportsSeen()``. Drained by the
    /// once-a-second sampler and nobody else.
    public func takeTransportsSeen() -> String {
        motionRouter.takeTransportsSeen()
    }

    /// Which transport is carrying motion right now.
    ///
    /// Suspension is tested first rather than last. The three states it covers,
    /// no capture, an acquire waiting on the host, and a release part-way
    /// through, are all states in which the router must not send, so a snapshot
    /// that named the configured mode instead would be describing a transport
    /// that is not running. In practice the two orders agree:
    /// ``CursorSyncCoordinator/usesNormalizedDesktopMotion`` already requires
    /// Windows to hold ownership, which a release has just given up.
    ///
    /// An acquire in flight is tested twice over, because the two markers are
    /// set a few instructions apart: ``CursorSyncCoordinator/beginWindows(atTopLeft:)``
    /// moves ownership to `placingWindows` and the caller records
    /// ``pendingCursorCapture`` after it returns. Taking both closes the gap
    /// between them rather than leaving one publish in it.
    ///
    /// Suspended does not mean the host stops receiving motion. The NSEvent
    /// chain still runs and still sends, exactly as it does today; what
    /// suspends is the router's own send.
    private var pointerTransport: PointerMotionRouter.Transport {
        guard isCapturing, pendingCursorCapture == nil, !isReleasingPointer else {
            return .suspended
        }
        if case .placingWindows = cursorSync.ownership { return .suspended }
        if usesCursorSynchronizedRelativeMotion { return .normalized }
        if activePointerMode == .absolute { return .absolute }
        return .ordinary
    }

    /// Which source's deltas the router should act on.
    ///
    /// Two conditions, both required. The transport has to be the ordinary
    /// relative packet, because that is the only one raw unaccelerated deltas
    /// are right for: the normalized desktop path has to agree with the local
    /// macOS cursor at every handoff, and absolute mode's input is a position
    /// `GCMouseInput` does not report. GameController also has to be able to see
    /// a mouse, or naming it here would silence the AppKit path in favour of one
    /// that delivers nothing.
    ///
    /// The last of those is why the source's connect and disconnect
    /// notifications are watched: this answer is a snapshot, so a mouse
    /// disappearing has to republish rather than wait to be asked again.
    private func authoritativeDeltaSource(
        for transport: PointerMotionRouter.Transport
    ) -> PointerMotionRouter.DeltaSource {
        Self.deltaSource(for: transport,
                         gameControllerAvailable: gameControllerIsListed
                            && !gameControllerSilence.isSilent)
    }

    /// Whether GameController lists a mouse to read.
    private var gameControllerIsListed: Bool {
        gameControllerActivityOverride != nil || gameControllerMouse?.isAvailable == true
    }

    /// When GameController last delivered, or nil with no source to ask.
    private var gameControllerActivity: GCMouseActivity? {
        gameControllerActivityOverride?() ?? gameControllerMouse?.activity
    }

    /// Kept as one pure decision so tests do not depend on which physical mouse
    /// GameController happens to expose to the test process.
    nonisolated static func deltaSource(
        for transport: PointerMotionRouter.Transport,
        gameControllerAvailable: Bool
    ) -> PointerMotionRouter.DeltaSource {
        // Normalized stays on AppKit, and the reason is worth stating because
        // it looks like free latency to move it: `GCMouseInput` reports the
        // device's own counts, and the Caracal cursor has to land where the
        // local macOS cursor is. macOS gets there by applying a nonlinear,
        // speed-dependent acceleration curve to those counts, so no fixed
        // factor converts one into the other. Raw counts run roughly 3x fast on
        // a 2x panel, and correcting by the backing scale then runs slow there
        // and fast on a 1x panel, because the error is not a constant.
        // `NSEvent` deltas are already in the accelerated point space the local
        // cursor moves in, which is what makes the mapping hold at any window
        // size on any display.
        guard transport == .ordinary,
              gameControllerAvailable else { return .appKit }
        return .gameController
    }

    /// Turns one GameController mouse delta into the convention the router and
    /// the rest of this file use.
    ///
    /// Serval's `deltaY` is positive **downward**. That is `NSEvent.deltaY`'s
    /// convention, and ``releaseAtTrackedRelativeEdge(deltaX:deltaY:)`` is the
    /// proof of it: it reads a positive `deltaY` as pushing through the bottom
    /// of the host desktop, against a top-left-origin host position.
    ///
    /// GameController reports mouse Y upward. In a 49-second simultaneous
    /// sample the routed GameController and AppKit sums agreed in sign for 48
    /// seconds; the one disagreement contained a direction reversal inside the
    /// sampling window. The raw `mouseMovedHandler` delta therefore wants
    /// inverting before it means what the rest of this file means by `deltaY`.
    ///
    /// This is the only place the two conventions meet.
    ///
    /// Reachable from a test rather than private, so the direction is pinned by
    /// something that fails out loud if it is changed on a hunch instead of on
    /// a measurement.
    nonisolated static func routedDeltaY(
        fromGameController deltaY: Double
    ) -> Double {
        -deltaY
    }

    /// The edges the host cursor is pinned against, or an empty set when a
    /// tracked-edge handoff could not happen at all right now.
    ///
    /// Every guard ``releaseAtTrackedRelativeEdge(deltaX:deltaY:)`` runs before
    /// it looks at a coordinate is folded in here, in the same order: Default
    /// pointer mode, Cursor Sync enabled, a host position current for this
    /// ownership generation, handoff not suppressed, Windows holding ownership,
    /// no mouse button down on this controller's books, and none down as far as
    /// the window server is concerned either. Any one of them failing publishes
    /// an empty set, so the sample path tests membership and re-derives no
    /// policy of its own.
    ///
    /// What is deliberately left out is the per-edge half: the seam point from
    /// ``edgeCursorScreenPoint(_:atTopLeft:)`` and ``cursorEdgeHandoffAllowed``.
    /// Both are evaluated after the outward test in that method rather than
    /// before it, and both need the rendered viewport, so they stay on the main
    /// actor where the crossing is drained.
    private var pinnedHostEdges: PointerMotionRouter.HostEdges {
        guard activePointerMode == .relative,
              cursorSync.enabled,
              cursorSync.latestHostPositionIsCurrent,
              !cursorSync.handoffSuppressed,
              case .windows = cursorSync.ownership,
              pressedMouseButtons.isEmpty,
              windowServerPressedMouseButtons == 0,
              let position = cursorSync.latestHostPosition else { return [] }

        // The same test the release path uses: an exact 0 or 1 on an axis is
        // Windows reporting a cursor it has clamped to that desktop edge.
        var edges: PointerMotionRouter.HostEdges = []
        if position.x == 0 { edges.insert(.left) }
        if position.x == 1 { edges.insert(.right) }
        if position.y == 0 { edges.insert(.top) }
        if position.y == 1 { edges.insert(.bottom) }
        return edges.subtracting(refusedHandoffEdges)
    }

    /// Finishes a crossing the router raised, with the three steps the tracked
    /// edge release has always run: the exact seam point, the handoff gate, and
    /// a release that warps the still-hidden cursor there before revealing it.
    ///
    /// False means the crossing was not worth completing and the caller should
    /// carry on with the sample, which includes sending the outward motion the
    /// router held back for it. Three ways that happens. The generation moved
    /// on, so the crossing belongs to ownership that has already ended. The
    /// preconditions the snapshot was published under no longer hold, which is
    /// re-checked rather than trusted: a snapshot is what the main actor last
    /// saw, and a button going down where this monitor is not delivered events
    /// moves the state without moving the snapshot. Or the gate refuses the
    /// edge, which is the one case that also has to stop the fast path asking
    /// again.
    private func completeEdgeCrossing(
        _ crossing: PointerMotionRouter.PendingEdgeCrossing
    ) -> Bool {
        guard crossing.generation == cursorSync.ownershipGeneration else {
            // Raised under ownership that has ended. The motion held back
            // with it belongs to that ownership too.
            motionRouter.discardWithheldMotion()
            return false
        }
        guard pinnedHostEdges.contains(crossing.edge),
              let position = cursorSync.latestHostPosition,
              let target = edgeCursorScreenPoint(crossing.edge,
                                                 atTopLeft: position) else {
            return false
        }
        guard cursorHandoffIsAllowed(through: crossing.edge, at: target) else {
            refusedHandoffEdges.insert(
                PointerMotionRouter.HostEdges(crossing.edge))
            refusedHandoffPosition = position
            refusedHandoffGeneration = cursorSync.ownershipGeneration
            publishPointerPolicy()
            return false
        }
        cursorSync.note("router-edge edge=\(crossing.edge.rawValue) out=\(crossing.outwardDistance) gen=\(crossing.generation) host=(\(position.x),\(position.y)) target=\(NSStringFromPoint(target))")
        release(cursorAt: target)
        return true
    }

    // MARK: - GameController mouse

    /// Per-delta timing on both motion paths, Advanced Profiling only. With it
    /// off each handler pays one relaxed load & a branch.
    ///
    /// This is the only measurement of the GameController path, which is the
    /// path that carries motion whenever a `GCMouse` is attached. Before it,
    /// the only input number Serval published came from ``recordAge(of:delivered:)``
    /// on the AppKit path, and the router discards every AppKit submission while
    /// GameController is authoritative. The overlay was reporting the latency of
    /// events that were timed and then thrown away.
    public var recordsMotionTiming = false {
        didSet {
            appKitTiming.isRecording = recordsMotionTiming
            gameControllerTiming.isRecording = recordsMotionTiming
        }
    }

    /// Both paths' timing windows since this was last asked, and a fresh one.
    ///
    /// Read them together. The path with a nonzero `count` is the one the router
    /// acted on; the other one's zero is the router ignoring it, not the mouse
    /// being still.
    public func takeMotionTiming() -> MotionSourceTimingSamples {
        MotionSourceTimingSamples(appKit: appKitTiming.take(),
                                  gameController: gameControllerTiming.take())
    }

    /// Which source the router will act on right now, read from the same atomic
    /// word ``PointerMotionRouter/submit(deltaX:deltaY:from:)`` reads. The
    /// overlay needs it to know which path's numbers are the live ones.
    public var authoritativeMotionSource: PointerMotionRouter.DeltaSource {
        motionRouter.policy.deltaSource
    }

    /// Test seam for the GameController mouse. False in the app.
    ///
    /// `GCMouse.mice()` answers empty until the framework has finished its own
    /// HID enumeration, and the first `engage()` in a process is what starts
    /// that enumeration. Measured: zero mice immediately after the capture, two
    /// about 100 ms later, and two for the rest of the process. From that
    /// moment ``authoritativeDeltaSource(for:)`` names GameController, the
    /// router ignores every AppKit sample as a duplicate, and any test
    /// asserting the ordinary relative packet fails — whichever tests happened
    /// to be running when discovery landed, which is not the same set twice.
    ///
    /// Suppressing the source keeps a test process out of the real framework
    /// entirely, so no live mouse feeds a test's router and the AppKit path
    /// stays authoritative the way those tests describe it. The GameController
    /// branch of the decision is covered directly, on
    /// ``deltaSource(for:gameControllerAvailable:)``.
    var suppressesGameControllerMouse = false

    private func startGameControllerMouse() {
        guard !suppressesGameControllerMouse else { return }
        let source = gameControllerMouse ?? makeGameControllerMouse()
        gameControllerMouse = source
        source.start()
        observeGameControllerMice()
    }

    /// Sends one AppKit sample of game motion, in device counts, or doesn't,
    /// depending on which source owes the host that movement.
    ///
    /// With no GameController mouse listed this is the router & nothing
    /// else. With one, ``GameControllerSilence`` decides from when the sample
    /// happened: GameController already sent it, AppKit owes it across a
    /// handover, or GameController has gone quiet & AppKit takes over.
    ///
    /// While GameController is the source, the router discards every AppKit
    /// sample as a copy of a delta GameController already sent. Without the
    /// fallback, a GameController that lists a mouse & stops delivering stops
    /// the mouse in every stream until Serval is relaunched.
    ///
    /// Silence is judged only while Serval is the active app. GameController
    /// delivers to the front app, so silence behind another app is expected,
    /// & falling back there would drive a game from a background hover.
    private func submitGameMotion(deltaX: Double,
                                  deltaY: Double,
                                  eventTime: TimeInterval) -> PointerMotionRouter.SubmitOutcome {
        let policy = motionRouter.policy
        guard policy.transport == .ordinary,
              policy.deltaSource == .gameController || gameControllerSilence.isSilent,
              let activity = gameControllerActivity else {
            return motionRouter.submit(deltaX: deltaX, deltaY: deltaY, from: .appKit)
        }
        let neededEveryEvent = gameControllerSilence.needsEveryEvent
        let verdict = gameControllerSilence.appKitSample(
            deltaX: deltaX,
            deltaY: deltaY,
            eventTime: eventTime,
            now: uptime,
            activity: activity,
            judgesSilence: appIsActive)
        defer {
            if gameControllerSilence.needsEveryEvent != neededEveryEvent {
                applyMouseCoalescing(under: motionRouter.policy)
            }
        }
        switch verdict {
        case .covered:
            // Through the router while GameController is the source, so its
            // ignored count still says how many copies there were.
            guard policy.deltaSource == .gameController else { return .ignored }
            return motionRouter.submit(deltaX: deltaX, deltaY: deltaY, from: .appKit)
        case .send:
            return motionRouter.submit(deltaX: deltaX, deltaY: deltaY, from: .appKit)
        case .carry:
            return motionRouter.submitCarried(deltaX: deltaX, deltaY: deltaY)
        case .fellBack(let flip):
            pendingSourceFlip = flip
            publishPointerPolicy()
            return motionRouter.submit(deltaX: flip.carriedX,
                                       deltaY: flip.carriedY,
                                       from: .appKit)
        case .revived(let flip):
            // Sent before the policy moves: this sample happened while AppKit
            // was the source.
            let outcome = motionRouter.submit(deltaX: deltaX,
                                              deltaY: deltaY,
                                              from: .appKit)
            pendingSourceFlip = flip
            publishPointerPolicy()
            return outcome
        }
    }

    /// The device's own movement for one mouse event, in the counts
    /// `GCMouseInput` reports, or nil when the event carries none.
    ///
    /// `NSEvent.deltaX` & `deltaY` are points after the system's tracking
    /// speed & acceleration curve. `GCMouseInput`'s deltas aren't affected by
    /// either, so a game fed those points would move a different distance
    /// than the same game fed from GameController, & a handover between the
    /// two would change the scale in the middle of a movement. The
    /// unaccelerated movement rides the same event as two `CGEvent` fields,
    /// which puts both sources in one unit.
    ///
    /// Nil when both fields are zero: an event built without them, or one
    /// from a device that reports positions. The caller falls back to the
    /// accelerated delta there, which is the only movement that event has.
    ///
    /// Read from an event AppKit hasn't merged. A merged event keeps the last
    /// report's fields, not their sum; see ``coalescesMouseEvents(under:)``.
    nonisolated static func unacceleratedMotion(
        of event: NSEvent
    ) -> (deltaX: Double, deltaY: Double)? {
        guard let source = event.cgEvent else { return nil }
        let deltaX = source.getDoubleValueField(.eventUnacceleratedPointerMovementX)
        let deltaY = source.getDoubleValueField(.eventUnacceleratedPointerMovementY)
        guard deltaX != 0 || deltaY != 0 else { return nil }
        return (deltaX, deltaY)
    }

    private func stopGameControllerMouse() {
        gameControllerMouse?.stop()
        for observer in gameControllerMouseObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        gameControllerMouseObservers.removeAll(keepingCapacity: true)
    }

    /// The source is kept across captures rather than rebuilt, so its delta and
    /// stray counts describe the session instead of the last capture.
    ///
    /// The handler captures the router & its timing directly & never
    /// `self`. It runs on GameController's own queue, where a main-actor
    /// property is not reachable, and reaching for one would be the scheduling
    /// hop this whole path exists to remove.
    private func makeGameControllerMouse() -> GCMouseSource {
        GCMouseSource {
            [router = motionRouter, timing = gameControllerTiming] deltaX, deltaY in
            // Opened before the routing arithmetic and closed after the send, so
            // `work` covers everything this process does with a delta rather
            // than just the transport call.
            let started = timing.begin()
            _ = router.submit(deltaX: deltaX,
                              deltaY: StreamInputController.routedDeltaY(
                                  fromGameController: deltaY),
                              from: .gameController)
            timing.finish(started)
        }
    }

    /// Republishes when GameController's idea of what is attached changes.
    ///
    /// ``authoritativeDeltaSource(for:)`` asks `GCMouse.mice()` at publish
    /// time, and the published answer is what the NSEvent path checks before it
    /// declines to send. Without this, the last mouse disconnecting would leave
    /// a snapshot naming a source that has stopped delivering, and the pointer
    /// would stop moving with both paths believing the other one had it.
    ///
    /// `queue: .main` because the answer is main-actor state.
    private func observeGameControllerMice() {
        guard gameControllerMouseObservers.isEmpty else { return }
        let center = NotificationCenter.default
        gameControllerMouseObservers = [
            Notification.Name.GCMouseDidConnect,
            Notification.Name.GCMouseDidDisconnect,
            Notification.Name.GCMouseDidBecomeCurrent
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { [weak self] in
                    self?.publishPointerPolicy()
                }
            }
        }
    }

    private func beginLocalCursorCapture(at target: CursorCaptureTarget?) {
        relativeMotionRebase = cursor.beginCapture(
            association: localCursorAssociation,
            at: target,
            tracksRelativeMotion: activePointerMode == .relative)
        relativeMotionRebaseArmedAt = uptime
        if let relativeMotionRebase {
            cursorSync.note("relative-rebase armed dx=\(relativeMotionRebase.deltaX) dy=\(relativeMotionRebase.deltaY)")
        }
    }

    /// Applies a host-state transition to the motion transport. Entering a
    /// visible unrestricted desktop state re-seeds from Caracal's newest native
    /// position. Leaving it clears virtual-position rounding before the next
    /// delta goes to the ordinary relative path.
    ///
    /// A held mouse button holds the installed transport still. A drag is one
    /// gesture, and rebuilding the transport inside it warps the local cursor,
    /// arms a rebase, and hands Windows an absolute position: the window under
    /// the pointer jumps back and the phantom delta that follows ends the drag.
    /// Windows' own modal window-move loop clips the cursor, so a title-bar drag
    /// reports `cursorClipped` for a sample or two and would take that path on
    /// every such drag, and only in Default pointer mode, the only mode that
    /// rebases.
    /// Every other cursor transition in this file already refuses while a
    /// button is down.
    ///
    /// A movement under way holds it too, in one direction. Game motion is
    /// device counts & desktop motion is accelerated points over the viewport,
    /// so a switch in the middle of a movement changes how far the rest of it
    /// goes. Toward the desktop the switch waits for the first sample after
    /// ``motionPauseSeconds`` without one, or the first host report after
    /// such a pause: relative motion on a visible desktop is correct, only
    /// host-accelerated, so waiting costs nothing. Toward the game it doesn't
    /// wait. A game that hides the cursor in the middle of a movement reads
    /// raw input from that moment, & positions sent to it until the hand
    /// paused would be misread, so that switch is taken at once & logged.
    private func reconcileCursorSyncMotionChange(
        previouslyUsedNormalizedMotion: Bool
    ) {
        let usesNormalizedMotion = hostStateAllowsNormalizedMotion
        let installed = deferredMotionPathTransport ?? previouslyUsedNormalizedMotion
        let buttonIsDown = !pressedMouseButtons.isEmpty
            || windowServerPressedMouseButtons != 0
        let movementIsHeld = usesNormalizedMotion && !installed
            && isCapturing && movementIsUnderWay
        guard !buttonIsDown, !movementIsHeld else {
            if usesNormalizedMotion != previouslyUsedNormalizedMotion,
               deferredMotionPathTransport == nil {
                deferredMotionPathTransport = previouslyUsedNormalizedMotion
                deferredMotionPathSince = uptime
                cursorSync.note("motion-path deferred installed=\(previouslyUsedNormalizedMotion ? "normalized" : "relative") for=\(buttonIsDown ? "button" : "movement")")
            }
            return
        }
        // What a drag held back is the transport that stayed installed for the
        // whole gesture, not the state one packet ago: the host may have flipped
        // suppression several times while the button was down.
        let wasDeferred = deferredMotionPathTransport != nil
        let deferredSince = deferredMotionPathSince
        deferredMotionPathTransport = nil
        deferredMotionPathSince = nil
        guard usesNormalizedMotion != installed else { return }
        if let deferredSince {
            motionSwitchHeldFor = uptime - deferredSince
        }
        pointerPipeline.resetRelativeMotionAsPosition()
        guard isCapturing else { return }
        // A switch that waited starts from where the host cursor is now. The
        // client cursor was seeded when the host state changed, & relative
        // motion has moved the host cursor since without moving it.
        guard usesNormalizedMotion,
              let point = (wasDeferred ? cursorSync.latestHostPosition : nil)
                ?? cursorSync.clientCursorPosition else {
            beginLocalCursorCapture(at: nil)
            cursorSync.note("motion-path mode=relative")
            return
        }
        beginLocalCursorCapture(at: cursorCaptureTarget(atTopLeft: point))
        cursorSync.note("motion-path mode=normalized x=\(point.x) y=\(point.y)")
        synchronizeCursorAbsolutely(atTopLeft: point)
    }

    /// Whether a relative sample moved within the last
    /// ``motionPauseSeconds``. False when the clock reads earlier than the
    /// sample, which only a test's clock does.
    private var movementIsUnderWay: Bool {
        let since = uptime - lastRelativeMotionEventTime
        return since >= 0 && since < Self.motionPauseSeconds
    }

    /// The gap that separates two movements, measured from when the last
    /// sample happened. macOS hands mouse events over once per refresh of the
    /// main display, & a merged event is stamped with its first movement, so
    /// behind a 60 Hz main display a hand that is still moving shows up to
    /// 33 ms here. Fifty leaves a frame of room.
    private static let motionPauseSeconds: TimeInterval = 0.05

    /// Establishes the single authoritative starting point for both pointer
    /// modes through Moonlight's normal absolute input packet. For Default
    /// pointer mode this also seeds Cursor Sync's normalized accumulator and
    /// Moonlight's virtual cursor from the same point.
    private func synchronizeCursorAbsolutely(atTopLeft point: CGPoint) {
        if cursorSync.usesNormalizedDesktopMotion {
            cursorSync.seedClientCursor(atTopLeft: point)
        }
        pointerPipeline.resetRelativeMotionAsPosition()
        let sent = pointerPipeline.synchronizeAbsolutePosition(
            normalizedTopLeftX: point.x,
            normalizedTopLeftY: point.y)
        cursorSync.note("absolute-sync mode=\(activePointerMode.rawValue) x=\(point.x) y=\(point.y) sent=\(sent)")
    }

    /// Restores the Swift-side cursor after a fullscreen layout gate refused a
    /// host edge handoff. The host acquire has already placed Windows at this
    /// point, and normalized motion put Moonlight's virtual cursor there before
    /// Caracal reported the edge. Sending another absolute packet here lets a
    /// movement made during the ownership round trip appear first, then pulls
    /// Windows back to the edge for one frame. Keep the existing virtual point
    /// and restart only the accumulator whose rounding belongs to this
    /// generation.
    private func resumeNormalizedCursorAfterBlockedEdge(
        atTopLeft point: CGPoint
    ) {
        cursorSync.seedClientCursor(atTopLeft: point)
        pointerPipeline.resetRelativeMotionAsPosition()
        cursorSync.note("edge-reacquire-resume x=\(point.x) y=\(point.y) sent=false")
    }

    /// Replays physical movement held while a layout-gated edge opened its new
    /// ownership generation. The matching GameController sample sees the
    /// suspended router policy, so the AppKit copy retained here is the one
    /// authoritative copy of this movement.
    private func replayMotionDeferredDuringBlockedEdgeReacquire(
        _ pending: PendingCursorCapture
    ) {
        guard pending.keepsCaptureActive,
              pending.deferredDeltaX != 0 || pending.deferredDeltaY != 0 else {
            return
        }
        cursorSync.note("edge-reacquire-replay dx=\(pending.deferredDeltaX) dy=\(pending.deferredDeltaY)")
        if handleCursorSynchronizedRelativeMotion(
            deltaX: pending.deferredDeltaX,
            deltaY: pending.deferredDeltaY) {
            return
        }
        // The ordinary relative packet is device counts, whichever path the
        // replay takes to it.
        pointerPipeline.handleRelativeMotion(
            deltaX: pending.deferredCountsX,
            deltaY: pending.deferredCountsY)
    }

    private func deferMotionDuringBlockedEdgeReacquire(
        deltaX: Double,
        deltaY: Double,
        event: NSEvent
    ) -> Bool {
        guard var pending = pendingCursorCapture,
              pending.keepsCaptureActive else { return false }
        let counts = Self.unacceleratedMotion(of: event) ?? (deltaX, deltaY)
        pending.deferredDeltaX += deltaX
        pending.deferredDeltaY += deltaY
        pending.deferredCountsX += counts.deltaX
        pending.deferredCountsY += counts.deltaY
        pendingCursorCapture = pending
        return true
    }

    /// Click and in-window keyboard capture resample at acknowledgement time so
    /// motion during the short ownership handshake is not turned into another
    /// stale starting point. Outside-window capture deliberately keeps the
    /// tracked Windows point fixed.
    private func resolvedPoint(for pending: PendingCursorCapture) -> CGPoint {
        guard pending.refreshesFromLocalCursor else { return pending.point }
        return normalizedCursorPosition() ?? pending.point
    }

    private func engage(at target: CursorCaptureTarget?) {
        guard !isCapturing else { return }
        // AppKit coalesces mouse-moved and mouse-dragged events by default.
        // Whether capture wants them merged depends on which source is sending
        // what, so the publish below sets it. The value in force now is kept
        // for the release to put back.
        mouseCoalescingBeforeCapture = mouseCoalescing.isEnabled
        mouseCoalescingApplied = nil
        installedMotionLaw = nil
        isCapturing = true

        // Nothing tells an app that Mission Control has opened, so the watch
        // runs for as long as the pointer is held and asks.
        expose.start(onChange: { [weak self] showing in
            self?.exposeDidChange(showing: showing)
        })
        let modifiers = currentModifierFlags()
        keyboard.reset(to: modifiers)
        // Command and Option already down as capture starts never went down on
        // the host: Command-U to take the pointer back arrives with Command
        // held, and a hover capture can start while a modifier is held for
        // another application. Counted as on the host, their release went out
        // as a key-up with no press behind it, and a Windows-key one of those
        // opens the Start menu. Marked taken back, the release is absorbed and
        // the next ordinary key or click re-arms the modifier if it is still
        // held.
        if modifiers.contains(.command) { windowsKey.consume() }
        if modifiers.contains(.option) { altKey.consume() }
        // A hover capture leaves the keyboard with another application, so the
        // hotkey grab waits for the click that promotes it.
        if !capturesPointerWithoutKeyWindow {
            updateSystemShortcutCapture(for: modifiers)
        }
        refusedHandoffEdges = []
        // A separate deadline rather than seeding `lastUncoveredProbe`: that
        // cache holds real window-server answers, "uncovered" was never
        // asked, and the 250 ms it would buy does not outlast the app
        // switcher's fade anyway.
        occlusionProbeHoldoffUntil = uptime + Self.occlusionProbeEngageHoldoff
        pointerPipeline.reset()
        beginLocalCursorCapture(at: target)
        startBackgroundPointerWatch()
        // Before the publish below, so the snapshot can name GameController on
        // the same store that says capture is running.
        startGameControllerMouse()
        // Before the callback, so anything it reaches for sees the transport
        // the capture it is being told about is actually running.
        publishPointerPolicy()
        onCaptureChange?(true)
    }

    /// Watches a quiet hover capture: hands back a pointer that walked out from
    /// under it, or reconciles one that stopped over the stream.
    ///
    /// A local event monitor sees nothing once another application's window
    /// takes the pointer, so leaving is not an event this controller can be
    /// told about: it is the absence of them. The watch therefore asks the
    /// window server where the pointer actually is, but only once the motion
    /// has stopped arriving — while it is still arriving, AppKit routing it
    /// here is already the answer, and a probe would be a blocking round trip
    /// to say what the last event said.
    private func startBackgroundPointerWatch() {
        guard capturesPointerWithoutKeyWindow, backgroundPointerWatch == nil else { return }
        backgroundPointerWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Self.backgroundPointerWatchMilliseconds))
                guard !Task.isCancelled, let self else { return }
                checkBackgroundPointerSurface()
            }
        }
    }

    private func stopBackgroundPointerWatch() {
        backgroundPointerWatch?.cancel()
        backgroundPointerWatch = nil
    }

    /// One tick of that watch. Internal so a test can run it without waiting.
    func checkBackgroundPointerSurface() {
        guard isCapturing, capturesPointerWithoutKeyWindow else {
            stopBackgroundPointerWatch()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastBackgroundPointerEvent,
           now - last < Self.backgroundPointerWatchInterval {
            return
        }
        guard pointerOwnsStreamSurface() else {
            releaseBackgroundHoverCapture(reason: "watch")
            return
        }
        // This is the one safe time to compare absolute positions. Motion has
        // been quiet for a whole watch interval, the pointer is still on this
        // uncovered surface, and a background hover capture holds the real Mac
        // cursor rather than a parked one. Correct any remainder once, then the
        // seeded positions agree on later ticks.
        _ = realignedLoosePointer(afterDeltaX: 0,
                                  deltaY: 0,
                                  eventGapMilliseconds: nil)
    }

    /// Puts the host cursor back under a loose Mac cursor that has moved
    /// without this controller hearing about it.
    ///
    /// Only a background hover capture can produce that gap. Its pointer is
    /// the real one, so crossing a window that overlaps the video hands every
    /// event in between to that window's application, and this process is deaf
    /// for as long as the crossing takes. The watch releases the capture when
    /// it notices, but a fast crossing can be over before the next tick, and
    /// then the deltas resume from a point the hand left behind. That is the
    /// permanent offset: two cursors tracking each other perfectly, one detour
    /// apart.
    ///
    /// A comparison is meaningful only on the first event after a gap. During
    /// continuous motion `NSEvent.mouseLocation` is a live WindowServer sample
    /// while `clientCursorPosition` has consumed only the events ahead of this
    /// callback. Comparing them on every event therefore mistakes ordinary
    /// queued motion for a detour and makes the two positions fight.
    ///
    /// Include this event's own delta before comparing. The local point already
    /// includes it; the client accumulator does not until the normal path below
    /// handles it. Any disagreement left after both gates is missed movement,
    /// so placing from the Mac position is a correction rather than a guess.
    private func realignedLoosePointer(after event: NSEvent,
                                       deltaX: Double,
                                       deltaY: Double) -> Bool {
        guard holdsLoosePointer, event.timestamp > 0 else { return false }
        guard let previousTimestamp = lastLoosePointerMotionTimestamp else {
            lastLoosePointerMotionTimestamp = event.timestamp
            return false
        }
        // A stale event must not move the baseline backwards and make the next
        // current event look as if it followed a routing gap.
        guard event.timestamp >= previousTimestamp else { return false }
        lastLoosePointerMotionTimestamp = event.timestamp
        guard event.timestamp - previousTimestamp >= Self.loosePointerEventGap
        else { return false }
        return realignedLoosePointer(
            afterDeltaX: deltaX,
            deltaY: deltaY,
            eventGapMilliseconds: (event.timestamp - previousTimestamp) * 1_000)
    }

    /// Reconciles the normalized host cursor with the real Mac cursor. Callers
    /// decide when an absolute comparison is trustworthy: either the first
    /// event after a routing gap or the background watch after motion stops.
    private func realignedLoosePointer(afterDeltaX deltaX: Double,
                                       deltaY: Double,
                                       eventGapMilliseconds: Double?) -> Bool {
        guard holdsLoosePointer,
              cursorSync.usesNormalizedDesktopMotion,
              let viewport = cursorCaptureViewportProvider?(),
              viewport.width > 0, viewport.height > 0,
              let local = normalizedCursorPosition(),
              let tracked = cursorSync.clientCursorPosition else { return false }
        let expected = CGPoint(x: tracked.x + CGFloat(deltaX) / viewport.width,
                               y: tracked.y + CGFloat(deltaY) / viewport.height)
        let apart = CGPoint(x: (local.x - expected.x) * viewport.width,
                            y: (local.y - expected.y) * viewport.height)
        guard abs(apart.x) >= Self.loosePointerRealignDistance
                || abs(apart.y) >= Self.loosePointerRealignDistance else { return false }
        let reason = if let eventGapMilliseconds {
            "event-gap gapms=\(eventGapMilliseconds)"
        } else {
            "stopped"
        }
        cursorSync.note("loose-realign reason=\(reason) apart=\(NSStringFromPoint(apart)) local=(\(local.x),\(local.y)) expected=(\(expected.x),\(expected.y))")
        synchronizeCursorAbsolutely(atTopLeft: local)
        return true
    }

    /// A gap is only permission to compare; the position difference is still
    /// what decides. Twenty-five milliseconds stays below the surface watch's
    /// 120 ms tick, so a crossing that returns before that watch runs can still
    /// be corrected. Event timestamps keep a busy main thread draining a queued
    /// batch from manufacturing such a gap.
    private static let loosePointerEventGap: TimeInterval = 0.025

    /// Points. Below this the two are the same place: the accumulator works in
    /// fractions of the viewport & the Mac position is whole pixels, so they
    /// disagree in the last decimal even when nothing was missed.
    private static let loosePointerRealignDistance: CGFloat = 2

    /// Whether the pointer is in the strip the window's title bar occupies.
    ///
    /// The video surface ignores the safe area and draws behind a transparent
    /// title bar, so the top of the picture and the window's drag surface are
    /// the same pixels. AppKit already gives that band's *clicks* to the title
    /// bar; without this, hover took the pointer there anyway, and reaching for
    /// the title bar to move the window meant losing the cursor to the stream
    /// first.
    ///
    /// One way only. Nothing about leaving consults this: the handoff edge
    /// stays the true top of the video, so a captured cursor still exits where
    /// the picture ends rather than where the band begins.
    private func pointerIsInTitleBarBand() -> Bool {
        guard let band = cursorCaptureTitleBarBandProvider?(),
              band.height > 0 else {
            // Fullscreen has no title bar to reach for and reports no band.
            // Anywhere else, this says the window geometry never arrived.
            cursorSync.note("hover-band absent mac=\(NSStringFromPoint(macPointerLocation))")
            return false
        }
        // Extended downward by a margin, because the band's own mouse events
        // never reach this controller. AppKit gives them to the title bar view,
        // which sits above the video in the same window, so the first hover
        // this sees on the way in from above already sits below the title bar:
        // a gate exactly the width of the band gets no chance to fire, and
        // entering a backgrounded stream from the top captured instantly. The
        // margin is the reaction distance, so the pointer has to be clear of
        // the title bar before hover arms rather than merely past it.
        let reachable = CGRect(x: band.minX,
                               y: band.minY - Self.titleBarBandEntryMargin,
                               width: band.width,
                               height: band.height + Self.titleBarBandEntryMargin)
        guard reachable.contains(macPointerLocation) else { return false }
        cursorSync.note("hover-gated band=\(NSStringFromRect(band)) reachable=\(NSStringFromRect(reachable)) mac=\(NSStringFromPoint(macPointerLocation))")
        return true
    }

    /// Points below the title bar that still count as reaching for it. A title
    /// bar is 32 points on macOS 26, so this roughly doubles the room the
    /// pointer has before the stream takes it.
    private static let titleBarBandEntryMargin: CGFloat = 28

    /// Whether the pointer is far enough inside the video to acquire from.
    ///
    /// ``normalizedCursorPosition()`` admits a point one unit outside, so a
    /// pointer resting on the seam still reads as owning the surface. That is
    /// right for "is this still ours" and wrong for "where should the Windows
    /// cursor go". On the seam the same point normalizes to an exact 0 or 1,
    /// which asks the host to pin its cursor to a desktop edge, and Cursor
    /// Sync's own rule then hands it back on the first outward movement: a
    /// pointer reaching for the title bar acquired and released once per
    /// entrance for as long as it sat there, driving the Windows cursor to the
    /// top of the desktop each time. Outside it there is no local point at
    /// all, and ``startCapture()`` falls through to a non-local fallback that
    /// has nothing to do with this entrance.
    ///
    /// Unknown or degenerate geometry answers yes, as
    /// ``pointerOwnsStreamSurface()`` does: a viewport this controller cannot
    /// resolve is not a reason to refuse the capture the user asked for.
    private func pointerIsClearOfViewportSeam() -> Bool {
        guard let viewport = cursorCaptureViewportProvider?(),
              viewport.width > 2, viewport.height > 2 else { return true }
        return viewport.insetBy(dx: 1, dy: 1).contains(macPointerLocation)
    }

    /// Whether the real Mac pointer is over the streamed video with nothing in
    /// front of it. Unknown geometry answers yes: a capture is not worth
    /// dropping over a viewport this controller cannot resolve.
    private func pointerOwnsStreamSurface() -> Bool {
        guard let viewport = cursorCaptureViewportProvider?(),
              viewport.width > 0, viewport.height > 0 else { return true }
        let point = macPointerLocation
        guard viewport.insetBy(dx: -1, dy: -1).contains(point) else { return false }
        return !cursorIsCoveredNow(at: point)
    }

    /// Chooses one point inside the current video surface in AppKit's global
    /// coordinate space. Capture and edge release pass that same point through
    /// the same Quartz-global warp, so entering and leaving cannot disagree
    /// about a secondary display's origin or Y axis.
    ///
    /// Keeping this decision separate from hiding and disassociation lets a
    /// keyboard capture park the local hit-test point without changing the
    /// click and foreground capture paths.
    private func cursorCaptureTarget(atTopLeft normalizedPoint: CGPoint) -> CursorCaptureTarget? {
        if let cursorTargetOverride { return cursorTargetOverride() }
        guard let currentWindow = windowProvider?() ?? window else {
            return nil
        }

        let viewport: CGRect
        if let provided = cursorCaptureViewportProvider?(),
           provided.width > 0, provided.height > 0 {
            viewport = provided
        } else if let content = currentWindow.contentView {
            let contentInWindow = content.convert(content.bounds, to: nil)
            viewport = currentWindow.convertToScreen(contentInWindow)
        } else {
            return nil
        }
        guard viewport.width > 0, viewport.height > 0 else { return nil }

        // Keep a point off the half-open edge used for window hit-testing. One
        // point is enough, and scales down for a transient zero-sized layout.
        let inset = min(1, min(viewport.width, viewport.height) / 4)
        let safeRect = viewport.insetBy(dx: inset, dy: inset)
        let desired = CursorCoordinateSpace.appKitPoint(
            fromNormalizedTopLeft: normalizedPoint, in: viewport)
        let screenPoint = CGPoint(
            x: min(max(desired.x, safeRect.minX), safeRect.maxX),
            y: min(max(desired.y, safeRect.minY), safeRect.maxY))

        return CursorCaptureTarget(appKitScreenPoint: screenPoint)
    }

    /// Gives the pointer back to the Mac: restores the cursor and tells the
    /// host that every key and mouse button this controller sent down is now
    /// up. Does nothing if not capturing, and is safe to call twice.
    ///
    /// The monitor stays installed. Releasing the pointer is not the same as
    /// leaving the stream, and the window still needs Escape swallowed and the
    /// chord answered. ``endGuarding()`` is what takes the monitor away.
    ///
    /// The modifier release is not optional. Every way out of capture involves
    /// modifiers being held at the moment it happens, so without it the host is
    /// left believing Control and Option are still down.
    public func stopCapture() {
        release()
    }

    /// Lets go of every host-side input without giving macOS the cursor.
    ///
    /// A held Command-W or Command-Q consumes the matching key-up while it
    /// waits, so Windows still needs synthetic releases for anything it saw go
    /// down. The stream window remains key throughout that hold, though, and
    /// cursor ownership is independent of those remote key and button states.
    private func releaseRemoteInput() {
        // The synthetic button releases below empty ``pressedMouseButtons``,
        // which is one of the gates on the published edge set.
        defer { publishPointerPolicy() }
        heldEditingShortcut = nil
        fullscreenChordIsDown = false
        statsOverlayChordIsDown = false
        microphoneChordIsDown = false
        guard isCapturing else {
            windowsKey.reset()
            altKey.reset()
            return
        }
        _ = pointerPipeline.cancelAllTrackpadTouches()
        pointerPipeline.reset()
        for keyCode in pressedKeys.sorted() {
            sendKeyboardEvent(keyCode, CChar(KEY_ACTION_UP), 0)
        }
        pressedKeys.removeAll(keepingCapacity: true)
        for button in pressedMouseButtons.sorted() {
            sendMouseButtonEvent(CChar(BUTTON_ACTION_RELEASE), button)
        }
        pressedMouseButtons.removeAll(keepingCapacity: true)
        // A press that was never sent gets no release, or the host sees a
        // Windows key go up that never went down and opens the Start menu.
        // Both ways a press can go unsent count: held back waiting for a key,
        // and taken back because that key was a translated chord. Read before
        // the translator is reset, because ``hostHolds(_:)`` consults it.
        let hostHeld = keyboard.downModifierKeyCodes.filter { hostHolds($0) }
        keyboard.reset()
        // Option held as capture ends has its Alt on the host, and releasing it
        // with nothing since the press would focus the Windows menu bar.
        if hostHeld.contains(Self.altKeyCode) || hostHeld.contains(Self.windowsKeyCode) {
            sendKeyboardEvent(Self.menuMaskKeyCode, CChar(KEY_ACTION_DOWN), 0)
            sendKeyboardEvent(Self.menuMaskKeyCode, CChar(KEY_ACTION_UP), 0)
        }
        for keyCode in hostHeld {
            sendKeyboardEvent(keyCode, CChar(KEY_ACTION_UP), 0)
        }
        windowsKey.reset()
        altKey.reset()
        systemShortcuts.release()
    }

    private func release(cursorAt point: CGPoint? = nil,
                         keepingCursorInPlace: Bool = false) {
        // Suspend the sample path for the whole of this, not just for the part
        // after ``isCapturing`` goes false. A release walks ownership, the
        // pending acquire, and the local cursor back one step at a time, and a
        // delta arriving on another thread partway through would be acting on
        // half of a state change. The flag is what makes the suspension cover
        // the early returns below as well.
        isReleasingPointer = true
        publishPointerPolicy()
        defer {
            isReleasingPointer = false
            publishPointerPolicy()
        }
        // Read before the flag it depends on is cleared below.
        let pointerWasLoose = holdsLoosePointer
        relativeMotionRebase = nil
        deferredMotionPathTransport = nil
        deferredMotionPathSince = nil
        // Whatever a crossing held back is what carried the pointer out, or
        // belongs to a capture that's ending.
        motionRouter.discardWithheldMotion()
        pointerPipeline.resetRelativeMotionAsPosition()
        lastUncoveredProbe = nil
        lastBackgroundPointerEvent = nil
        lastLoosePointerMotionTimestamp = nil
        heldEditingShortcut = nil
        fullscreenChordIsDown = false
        statsOverlayChordIsDown = false
        microphoneChordIsDown = false
        capturesPointerWithoutKeyWindow = false
        stopBackgroundPointerWatch()
        // Ordinary relative capture leaves the hidden Mac cursor parked where
        // ownership began while Windows continues moving from deltas. Its edge
        // handoff supplies a current point; other releases map the latest host
        // point. The normalized desktop path stays associated and needs neither.
        // A loose pointer is placed by the hand, not by this. It is already at
        // the seam the edge crossing computed, because it walked there, so the
        // warp would move it by a point or two and cost far more than that:
        // `CGWarpMouseCursorPosition` opens the window server's local-event
        // suppression interval, and the `CGAssociateMouseAndMouseCursorPosition`
        // that normally closes it is one of the calls an inactive application
        // does not get. The pointer stopped dead for a beat on the way out of a
        // backgrounded stream, at the border only, which is the only release
        // that asks for a point.
        //
        // Resolve this before releaseWindows() changes ownership back to macOS.
        let resolvedCursorPoint = keepingCursorInPlace || pointerWasLoose
            ? nil
            : (point ?? synchronizedReleaseCursorScreenPoint())
        // The watch outlives this one release when Exposé is the reason for it,
        // since its disappearing is what brings the pointer back.
        if !releasedForExpose { expose.stop() }
        cursorSync.releaseWindows()
        if let pending = pendingCursorCapture {
            cancelCursorAcquireTimeout()
            pendingCursorCapture = nil
            // Deliberately no `cursorSync.reset()`. The release above has
            // already closed the generation this acquire opened, and reset is
            // session teardown: it also forgets ``latestHostPosition``, which
            // an ordinary release keeps on purpose. Dropping it here meant a
            // hover that ended before the host acknowledged left the next
            // non-local acquisition with no host point to restore, and
            // `startCapture()` fell through to its last-resort video centre —
            // the Windows cursor jumping to the middle of the desktop.
            if !pending.keepsCaptureActive {
                return
            }
        }
        guard isCapturing else { return }
        // The pointer is going back to macOS, so a handler that kept firing
        // would be feeding motion into a stream nobody is pointing at.
        stopGameControllerMouse()
        releaseRemoteInput()
        isCapturing = false
        // A switch is a change inside one capture. The next capture's first
        // law isn't one.
        installedMotionLaw = nil
        gameControllerSilence.reset()
        // Coalescing is a process-wide setting, so it goes back to what it
        // was before this capture with the pointer.
        if let before = mouseCoalescingBeforeCapture {
            mouseCoalescing.isEnabled = before
            mouseCoalescingBeforeCapture = nil
            mouseCoalescingApplied = nil
        }
        cursor.release(atAppKitScreenPoint: resolvedCursorPoint)
        onCaptureChange?(false)
    }

    /// Maps the current host cursor into the stream surface for a non-edge
    /// relative release. Absolute mode keeps the Mac cursor associated and
    /// already has the right local point. Normalized desktop motion drives the
    /// host cursor from this Mac, so its own accumulator is the authoritative
    /// point; plain relative asks the host's latest sample. A locked game marks
    /// handoff as suppressed, where its centred or hidden Windows cursor is not
    /// meaningful.
    private func synchronizedReleaseCursorScreenPoint() -> CGPoint? {
        guard activePointerMode == .relative,
              cursorSync.enabled,
              !cursorSync.handoffSuppressed,
              case .windows = cursorSync.ownership else {
            return nil
        }
        let usesNormalizedMotion = usesCursorSynchronizedRelativeMotion
        let position = usesNormalizedMotion
            ? cursorSync.clientCursorPosition
            : cursorSync.latestHostPosition
        guard let position,
              let target = cursorCaptureTarget(atTopLeft: position) else {
            return nil
        }
        cursorSync.note("release-map mode=\(usesNormalizedMotion ? "normalized" : "relative") x=\(position.x) y=\(position.y) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero)) target=\(NSStringFromPoint(target.appKitScreenPoint))")
        return target.appKitScreenPoint
    }

    /// Where the pointer is, with a seam for tests: the live one belongs to
    /// whoever is using the Mac, and it moves while a test is running.
    private var macPointerLocation: CGPoint {
        macPointerLocationOverride?() ?? NSEvent.mouseLocation
    }

    /// Which mouse buttons are held as far as the window server is concerned,
    /// with a seam for tests for the same reason ``macPointerLocation`` has one.
    /// This one is not the buttons on this controller's books: it counts a
    /// press that went down anywhere in the session, including before the
    /// stream window existed and including one this monitor never saw.
    ///
    /// Every gate that reads it refuses while a button is down, so an unseamed
    /// read makes a whole family of assertions depend on whether the person
    /// running the suite happened to be clicking. Sampled during one run it
    /// read nonzero in 30% of samples, and a different test failed on each of
    /// four consecutive runs.
    private var windowServerPressedMouseButtons: Int {
        pressedMouseButtonsOverride?() ?? NSEvent.pressedMouseButtons
    }

    private var appIsActive: Bool {
        appIsActiveOverride?() ?? (NSApp?.isActive ?? false)
    }

    /// The monotonic clock, with a seam for tests for the same reason
    /// ``windowServerPressedMouseButtons`` has one: a rebase debt expires on it,
    /// and a test that has to sleep to prove that is a test that will flake.
    private var uptime: TimeInterval {
        uptimeOverride?() ?? ProcessInfo.processInfo.systemUptime
    }

    /// Whether this capture is holding the user's own cursor instead of a
    /// parked one.
    ///
    /// `CGDisplayHideCursor` and `CGAssociateMouseAndMouseCursorPosition(false)`
    /// are both ignored for an application that is not the active one. Measured
    /// on macOS 26 from a window-owning app that never activated: both calls
    /// return success, the cursor stays visible, and it keeps following the
    /// mouse. So a hover capture taken while another app is in front does not
    /// park anything. The real pointer walks with the hand, & the deltas this
    /// controller forwards happen to keep the two cursors on top of each other
    /// rather than being what holds them there.
    ///
    /// That makes the Mac position authoritative in this state and only this
    /// state. A focused capture really does park its cursor, where the Mac
    /// position is a stale point the accumulator has long since left.
    private var holdsLoosePointer: Bool {
        capturesPointerWithoutKeyWindow && !appIsActive
    }

    private func normalizedCursorPosition() -> CGPoint? {
        guard let viewport = cursorCaptureViewportProvider?(),
              viewport.width > 0, viewport.height > 0 else { return nil }
        let point = macPointerLocation
        guard viewport.insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        return CGPoint(x: (point.x - viewport.minX) / viewport.width,
                       y: (viewport.maxY - point.y) / viewport.height)
    }

    private func edgeCursorScreenPoint(
        _ edge: CursorSyncEdge,
        atTopLeft position: CGPoint
    ) -> CGPoint? {
        guard let viewport = cursorCaptureViewportProvider?(),
              viewport.width > 0, viewport.height > 0 else { return nil }
        let outwardDistance: CGFloat = 2
        let x = viewport.minX + viewport.width * position.x
        let y = viewport.maxY - viewport.height * position.y
        switch edge {
        case .left: return CGPoint(x: viewport.minX - outwardDistance, y: y)
        case .right: return CGPoint(x: viewport.maxX + outwardDistance, y: y)
        case .top: return CGPoint(x: x, y: viewport.maxY + outwardDistance)
        case .bottom: return CGPoint(x: x, y: viewport.minY - outwardDistance)
        case .none: return nil
        }
    }

    private func cursorHandoffIsAllowed(through edge: CursorSyncEdge,
                                        at point: CGPoint) -> Bool {
        let allowed = cursorEdgeHandoffAllowed?(edge, point) ?? true
        if !allowed {
            cursorSync.note("edge-gated edge=\(edge.rawValue) point=\(NSStringFromPoint(point))")
        }
        return allowed
    }

    /// Advances Default pointer mode through Cursor Sync's normalized desktop
    /// cursor. A boundary crossing is decided from this Mac event before any
    /// clamped absolute packet reaches Windows, so no 60 Hz host edge sample is
    /// required. False means the host state requires ordinary relative input.
    @discardableResult
    func handleCursorSynchronizedRelativeMotion(deltaX: Double,
                                                deltaY: Double) -> Bool {
        // The effective transport, not the host's latest word on it: a drag that
        // pinned this to ordinary relative must not resume here from a virtual
        // absolute cursor its own deltas left behind.
        guard usesCursorSynchronizedRelativeMotion,
              let viewport = resolvedMotionViewport(),
              viewport.width > 0, viewport.height > 0,
              let motion = cursorSync.advanceNormalizedDesktopMotion(
                deltaX: deltaX,
                deltaY: deltaY,
                viewportWidth: viewport.width,
                viewportHeight: viewport.height) else { return false }

        if releaseAtPredictedDesktopEdge(motion, viewport: viewport) {
            return true
        }
        _ = pointerPipeline.handleRelativeMotionAsPosition(
            deltaX: deltaX,
            deltaY: deltaY,
            viewportWidth: viewport.width,
            viewportHeight: viewport.height)
        return true
    }

    /// Releases through the strongest boundary crossed by one physical sample.
    /// The perpendicular coordinate is the newly accumulated one, so a large
    /// diagonal movement lands at the corresponding point on the Mac edge.
    private func releaseAtPredictedDesktopEdge(
        _ motion: CursorSyncDesktopMotion,
        viewport: CGRect
    ) -> Bool {
        guard pressedMouseButtons.isEmpty,
              windowServerPressedMouseButtons == 0 else { return false }

        var edge = CursorSyncEdge.none
        var gatePoint: CGPoint?
        var strength = 0.0
        let proposed = motion.proposedPosition
        let consider: (CursorSyncEdge, Bool, Double) -> Void = {
            candidate, crossed, candidateStrength in
            guard crossed, candidateStrength > strength,
                  let candidateTarget = self.edgeCursorScreenPoint(
                    candidate,
                    atTopLeft: motion.position),
                  self.cursorHandoffIsAllowed(through: candidate,
                                              at: candidateTarget) else { return }
            edge = candidate
            gatePoint = candidateTarget
            strength = candidateStrength
        }
        consider(.left, proposed.x < 0, -proposed.x * viewport.width)
        consider(.right, proposed.x > 1, (proposed.x - 1) * viewport.width)
        consider(.top, proposed.y < 0, -proposed.y * viewport.height)
        consider(.bottom, proposed.y > 1, (proposed.y - 1) * viewport.height)
        guard edge != .none, let gatePoint else { return false }

        cursorSync.note("normalized-local-edge edge=\(edge.rawValue) proposed=(\(proposed.x),\(proposed.y)) position=(\(motion.position.x),\(motion.position.y)) viewport=\(NSStringFromRect(viewport)) gate=\(NSStringFromPoint(gatePoint))")
        // The disassociated hidden cursor sat parked while the normalized
        // cursor moved, so revealing in place would surface it at a stale
        // point. The gate point is the exact crossing this sample computed;
        // release() places the cursor there while it is still hidden, so the
        // user only ever sees it appear on the seam.
        release(cursorAt: gatePoint)
        return true
    }

    /// Completes a relative handoff from current client motion instead of
    /// asking a clamped Windows cursor to demonstrate the same movement twice.
    /// There is no distance threshold or timer: an edge sample plus one outward
    /// physical delta is the whole gesture.
    func releaseAtTrackedRelativeEdge(deltaX: Double,
                                      deltaY: Double) -> Bool {
        guard activePointerMode == .relative,
              cursorSync.enabled,
              cursorSync.latestHostPositionIsCurrent,
              !cursorSync.handoffSuppressed,
              case .windows = cursorSync.ownership,
              pressedMouseButtons.isEmpty,
              windowServerPressedMouseButtons == 0,
              let position = cursorSync.latestHostPosition else { return false }

        var edge = CursorSyncEdge.none
        var target: CGPoint?
        var strength = 0.0
        let consider: (CursorSyncEdge, Bool, Double) -> Void = {
            candidate, isOutward, candidateStrength in
            guard isOutward, candidateStrength > strength else { return }
            guard let candidateTarget = self.edgeCursorScreenPoint(
                candidate, atTopLeft: position),
                  self.cursorHandoffIsAllowed(through: candidate,
                                              at: candidateTarget) else { return }
            edge = candidate
            target = candidateTarget
            strength = candidateStrength
        }
        consider(.left, position.x == 0 && deltaX < 0, -deltaX)
        consider(.right, position.x == 1 && deltaX > 0, deltaX)
        consider(.top, position.y == 0 && deltaY < 0, -deltaY)
        consider(.bottom, position.y == 1 && deltaY > 0, deltaY)
        guard edge != .none, let target else {
            return false
        }

        cursorSync.note("relative-local-edge edge=\(edge.rawValue) delta=(\(deltaX),\(deltaY)) host=(\(position.x),\(position.y)) viewport=\(NSStringFromRect(cursorCaptureViewportProvider?() ?? .zero)) target=\(NSStringFromPoint(target))")
        release(cursorAt: target)
        return true
    }

    /// Completes an associated absolute-pointer handoff only through an edge
    /// permitted by the current window geometry. In fullscreen the app narrows
    /// this to the aligned span of an adjacent display; in a window every edge
    /// remains available.
    func releaseAtLocalAbsoluteEdge(at point: CGPoint,
                                    viewport: CGRect) -> Bool {
        guard activePointerMode == .absolute,
              !viewport.contains(point),
              case .windows = cursorSync.ownership,
              !cursorSync.handoffSuppressed,
              pressedMouseButtons.isEmpty,
              windowServerPressedMouseButtons == 0 else { return false }

        var edge = CursorSyncEdge.none
        var strength = 0.0
        let consider: (CursorSyncEdge, Bool, Double) -> Void = {
            candidate, isOutside, candidateStrength in
            guard isOutside,
                  edge == .none || candidateStrength > strength,
                  self.cursorHandoffIsAllowed(through: candidate,
                                              at: point) else { return }
            edge = candidate
            strength = candidateStrength
        }
        consider(.left, point.x <= viewport.minX, viewport.minX - point.x)
        consider(.right, point.x >= viewport.maxX, point.x - viewport.maxX)
        consider(.top, point.y >= viewport.maxY, point.y - viewport.maxY)
        consider(.bottom, point.y <= viewport.minY, viewport.minY - point.y)
        guard edge != .none else { return false }

        cursorSync.note("absolute-local-edge edge=\(edge.rawValue) mac=\(NSStringFromPoint(point)) viewport=\(NSStringFromRect(viewport))")
        release()
        return true
    }

    /// Releases Cursor Sync when the native Windows cursor maps to a part of
    /// the stream covered by another Mac window. AppKit answers with the
    /// frontmost window that would receive a click at this exact point, so this
    /// respects real window hit testing without Accessibility or screen-recording
    /// permission. The one-point inset leaves physical/window edge handoff to
    /// its existing path.
    private func releaseIfHostCursorIsCovered(_ packet: CursorSyncPacket) {
        guard isCapturing,
              cursorSync.enabled,
              !cursorSync.handoffSuppressed,
              case .windows = cursorSync.ownership,
              pressedMouseButtons.isEmpty,
              windowServerPressedMouseButtons == 0,
              let viewport = cursorCaptureViewportProvider?(),
              viewport.width > 2, viewport.height > 2 else { return }

        let hostPoint = CursorCoordinateSpace.appKitPoint(
            fromNormalizedTopLeft: CGPoint(
                x: CGFloat(packet.x) / 65_535,
                y: CGFloat(packet.y) / 65_535),
            in: viewport)
        // The normalized client point is Serval's own accumulator expressed in
        // this exact viewport, which also keeps this check deterministic for
        // callers that provide capture geometry. Ordinary relative capture
        // maps the Windows sample instead.
        let trackedPoint = cursorSync.clientCursorPosition.map {
            CursorCoordinateSpace.appKitPoint(fromNormalizedTopLeft: $0,
                                              in: viewport)
        }
        let screenPoint = activePointerMode == .absolute
            ? macPointerLocation
            : (usesCursorSynchronizedRelativeMotion ? trackedPoint : nil)
                ?? hostPoint
        guard viewport.insetBy(dx: 1, dy: 1).contains(screenPoint),
              cursorIsCovered(at: screenPoint) else { return }

        cursorSync.note("occlusion-release mode=\(activePointerMode.rawValue) point=\(NSStringFromPoint(screenPoint)) viewport=\(NSStringFromRect(viewport))")
        // Absolute mode's associated cursor is already where the user left it;
        // both relative transports park disassociated and need the warp.
        release(cursorAt: activePointerMode == .absolute ? nil : screenPoint)
    }

    /// Whether another window covers the point the Windows cursor is at.
    ///
    /// Rate-limited, and that is the whole point of this method existing
    /// separately from the probe below. The host reports its cursor at 60 Hz
    /// and every report used to ask the window server this question, which is
    /// a synchronous IPC round trip: `NSWindow.windowNumber(at:...)` reaches
    /// `SLSCopyWindowRoutingRecordsForScreenLocation` and blocks the main
    /// thread until WindowServer answers.
    ///
    /// WindowServer is the same process compositing the stream. At 3440x1440
    /// and 200 fps it has no spare time, so 60 blocking calls a second queue
    /// behind the compositor and the main thread waits with them. A spindump
    /// caught exactly that, `blocked by turnstile waiting for WindowServer`,
    /// and the session tapes recorded main-thread stalls of 1.2, 3.2 and
    /// 3.7 seconds. Nothing can be delivered to the app while it is blocked,
    /// so mouse events arrived in bursts hundreds of milliseconds old: the
    /// stream's own cursor went sticky because of a check meant to notice
    /// something covering it.
    ///
    /// A window covering the video is a state that persists, not an instant to
    /// catch, so asking four times a second finds it just as reliably at a
    /// fifteenth of the cost.
    private func cursorIsCovered(at screenPoint: CGPoint) -> Bool {
        let now = uptime
        // A capture engaging is not a screen that has settled. Command-Tabbing
        // back into a fullscreen stream re-engages about 45 ms after
        // activation, the first 60 Hz host report lands within 17 ms of that,
        // and the app switcher's dismissal panel is still fading over the
        // video. Its window answers this probe, so the fresh capture was
        // released before the user's first input arrived, with nothing left to
        // re-engage it: session-1786943279 dropped 37 of 149 returns that way
        // on a 1470x956 built-in panel, against 2 of 607 the previous session
        // on a 3440x1440 display the switcher covers proportionally less of.
        // Anything really covering the video is still there when this opens.
        if now < occlusionProbeHoldoffUntil {
            return false
        }
        // Only the negative answer is cached. A positive one releases the
        // cursor immediately, and the `isCapturing` guard above then stops the
        // probe running at all, so there is nothing to reuse and a stale yes
        // would hand the pointer back for a point the cursor has since left.
        if let last = lastUncoveredProbe, now - last < Self.occlusionProbeInterval {
            return false
        }
        let covered = cursorIsCoveredNow(at: screenPoint)
        lastUncoveredProbe = covered ? nil : now
        return covered
    }

    /// The window-server question itself. Costs a blocking round trip.
    private func cursorIsCoveredNow(at screenPoint: CGPoint) -> Bool {
        if let cursorOcclusionProbeOverride {
            return cursorOcclusionProbeOverride(screenPoint)
        }
        guard let streamWindow = windowProvider?() ?? window,
              streamWindow.windowNumber > 0 else { return false }
        let frontmost = NSWindow.windowNumber(
            at: screenPoint,
            belowWindowWithWindowNumber: 0)
        return frontmost > 0 && frontmost != streamWindow.windowNumber
    }

    /// Four times a second. Fast enough that a notification landing over the
    /// video is noticed before the user has finished reading it, and slow
    /// enough to be invisible next to everything else the main thread does.
    private static let occlusionProbeInterval: TimeInterval = 0.25

    /// When the probe last answered "nothing is covering it". Nil forces the
    /// next report to ask.
    private var lastUncoveredProbe: TimeInterval?

    /// How long a fresh capture ignores the occlusion probe. The app
    /// switcher's dismissal animation runs about 0.3 s past the switch it
    /// commits; a full second also outlasts the window server registering the
    /// just-reordered fullscreen window at 60 Hz composite rates. A window
    /// that genuinely covers the video persists, so the probe still catches it
    /// on the first report after this opens, at most a second late.
    private static let occlusionProbeEngageHoldoff: TimeInterval = 1.0

    /// The uptime before which `cursorIsCovered(at:)` answers no without
    /// asking. Armed by `engage(at:)`.
    private var occlusionProbeHoldoffUntil: TimeInterval = 0

    /// Hover capture re-hides the cursor after physical events, and this is how
    /// often that re-hide is allowed to reach the window server.
    private static let cursorObscureInterval: TimeInterval = 0.25
    private var lastCursorObscure: TimeInterval = 0

    /// Starts a held menu action that AppKit matched before the local event
    /// monitor could see it. Command-W and Command-Q arrive this way.
    public func beginHeldActionFromMenu(_ action: InputActionID, macKeyCode: UInt16) {
        guard isStreaming, action.isHeld else { return }
        beginHeldAction(action, macKeyCode: macKeyCode)
    }

    /// Starts a held chord, from either of the two places one can be noticed.
    ///
    /// Releasing remote input first is not optional, and both paths need it.
    /// The cursor itself stays captured unless the held action completes and
    /// ends the stream. The app answers a hold with the event queue held shut:
    /// it takes key-ups out of the queue
    /// without dispatching them and discards the rest on the way out, so a
    /// modifier let go during the hold never reaches this monitor and never
    /// reaches the host. Without the remote releases the host is left believing
    /// the Windows key is still down, which is the thing every other release in
    /// this file exists to prevent. The menu path needs it for a second reason:
    /// the menu command changes focus, so the matching key-up was never coming
    /// here anyway.
    private func beginHeldAction(_ action: InputActionID, macKeyCode: UInt16) {
        releaseRemoteInput()
        onHeldAction?(action, macKeyCode)
    }

    // MARK: - Event handling

    func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        // Two readings of the same uptime clock. `delivered` is when AppKit's
        // local monitor called this app. The gap back to `NSEvent.timestamp`
        // is the delivery age visible at that API boundary; the gap forward
        // is work inside Serval. It does not claim where inside macOS the first
        // gap accumulated.
        let delivered = ProcessInfo.processInfo.systemUptime
        let result = handle(event)
        recordAge(of: event, delivered: delivered)
        return result
    }

    /// Takes the mouse-motion age sample and clears the window, which the
    /// once-a-second sampler does so each reading describes its own second.
    public func takeInputAge() -> InputAgeStatistics {
        let taken = inputAge
        inputAge.reset()
        return taken
    }

    /// How long this mouse-motion event waited between its AppKit event stamp
    /// and Serval finishing with it.
    ///
    /// Measured after the handler rather than before, so it covers the
    /// translation and the `LiSend*` call as well as the hop into this process.
    /// Only while capturing: an event that was going to be passed through
    /// anyway never reached the host and its age says nothing about input
    /// latency.
    ///
    /// ### This is the AppKit path's number, not the stream's
    ///
    /// It keeps recording while GameController is the authoritative source,
    /// because NSEvent delivery is worth measuring on its own: it is where a
    /// display-refresh burst shows up, and the trackpad has no `GCMouse` entry
    /// on some Macs. But while `GCMouse` is attached, every event timed here is
    /// then discarded by ``PointerMotionRouter/submit(deltaX:deltaY:from:)``,
    /// so this number is not the latency of anything the host received. Read
    /// ``takeMotionTiming()`` for that, and `msrc` on the tape for which path
    /// was live. The spike log below is gated accordingly: an event that was
    /// never going to be sent arriving late is not a failure.
    ///
    /// `NSEvent.timestamp` and `systemUptime` are both seconds since boot on
    /// the same clock, which is what makes subtracting them mean anything.
    private func recordAge(of event: NSEvent, delivered: Double) {
        guard isCapturing, Self.motionAgeEventTypes.contains(event.type) else { return }
        let finished = ProcessInfo.processInfo.systemUptime
        let waiting = (delivered - event.timestamp) * 1000
        let handling = (finished - delivered) * 1000
        // Motion-carrying events record their magnitude, so a late event's
        // delta says whether it carried bunched motion or just a stale stamp.
        let delta: Double = switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            abs(event.deltaX) + abs(event.deltaY)
        default: 0
        }
        inputAge.record(milliseconds: waiting + handling, waitingMilliseconds: waiting,
                        deliveredAt: delivered, deltaMagnitude: delta)

        // A spike says which half it came from, once a second at most. Chasing
        // the last one without this produced a change that made things worse,
        // so the split is logged rather than guessed at.
        // Advanced Profiling only: the ordinary case is a spike in the few
        // milliseconds after capture engages, which the tape covers anyway.
        guard logsProfilingEvents,
              waiting + handling > Self.spikeThresholdMilliseconds,
              waiting + handling < InputAgeStatistics.implausibleMilliseconds,
              finished - lastSpikeLogTime > 1 else {
            return
        }
        lastSpikeLogTime = finished
        ServalLog.event(.inputSpike, String(
            format: "mouse-motion spike %.1f ms: %.1f ms before AppKit's local monitor, %.2f ms in Serval",
            waiting + handling, waiting, handling))
    }

    /// Worth a log line. 20 ms was too high: it caught nothing while a spike
    /// was being felt, and the session it happened in reported a 4.04 ms 95th
    /// percentile. Three times the normal 4 ms is the thing to hear about.
    private static let spikeThresholdMilliseconds = 12.0

    // MARK: - Stale-straggler filter

    /// Older than this, a relative delta is history, not input. Normal ages
    /// run under 8 ms even at 6,000 events a second; the stragglers the
    /// tapes caught run ~100 ms. 25 ms splits those cleanly.
    private static let staleMotionSeconds = 0.025
    /// Stale relative deltas dropped since the window opened; taken and
    /// reset by the once-a-second sampler alongside the age statistics.
    public private(set) var staleMotionDropped = 0

    /// Takes the stale-drop count and clears it, the sampler's counterpart
    /// to ``takeInputAge()``.
    public func takeStaleMotionDropped() -> Int {
        let taken = staleMotionDropped
        staleMotionDropped = 0
        return taken
    }

    /// The stale-straggler filter. macOS 26's input path holds a
    /// subset of mouse events in a roughly 100 ms bucket while the
    /// rest flow at full rate: the session tapes show single 0-3
    /// count deltas stamped ~103 ms old arriving mid-burst among
    /// thousands of fresh events per second. Forwarded in arrival
    /// order, each one jerks a raw-input game's aim against the
    /// fresh motion; on the desktop the same event nudges the cursor
    /// a pixel and nobody notices, so the lag only shows in games. A
    /// delta that is old news while fresh motion is actively flowing
    /// is noise from the past, so it is dropped. The freshness guard
    /// keeps the filter from ever deadening the mouse: with no
    /// recent fresh event, an old one is genuine backlog (sleep,
    /// stall, focus change) and still goes through.
    /// Counted but no longer dropped. The tapes showed the throttle
    /// diverts ~33 ms contiguous slices of the stream (about 200
    /// events per bout at 6 kHz), not stray singletons: dropping a
    /// slice loses that much real aim distance (an undershoot skip),
    /// forwarding it is the catch-up lurch. Neither fixes what the
    /// OS already mangled, so motion is forwarded unmodified and the
    /// counter stays as the bout detector for the diagnostics.
    ///
    /// It needs `NSEvent.timestamp`, so it stays on the NSEvent path and keeps
    /// counting whichever source is doing the sending. `GCMouseInput` carries
    /// no timestamp for it to read.
    private func countStaleMotionStraggler(_ event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - event.timestamp > Self.staleMotionSeconds, event.timestamp > 0 {
            staleMotionDropped += 1
        }
    }
    private var lastSpikeLogTime = 0.0

    /// Only motion-bearing events feed the mouse-latency tile. Mixing keys and
    /// buttons into this window made a held shortcut look like a 604 ms mouse
    /// stall even though that event carried no motion. Scroll and magnify stay
    /// out because their timestamps describe a coalesced gesture batch.
    static let motionAgeEventTypes: Set<NSEvent.EventType> = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
    ]

    private static let pointerEventTypes: Set<NSEvent.EventType> = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .leftMouseUp,
        .rightMouseDown, .rightMouseUp,
        .otherMouseDown, .otherMouseUp,
        .scrollWheel, .magnify
    ]

    private static let pointerDownEventTypes: Set<NSEvent.EventType> = [
        .leftMouseDown, .rightMouseDown, .otherMouseDown
    ]

    /// The one entry point the monitor calls. Returns nil to swallow the event,
    /// or the event to let the app have it.
    private func handle(_ event: NSEvent) -> NSEvent? {
        // Hover capture deliberately leaves another window key. AppKit still
        // dispatches pointer events through the stream's active-always tracking
        // surface, so claim those without taking a key from the foreground
        // window. Every other event aimed elsewhere remains none of this
        // controller's business, including everything typed into Settings.
        let isBackgroundPointerEvent = capturesPointerWithoutKeyWindow
            && Self.pointerEventTypes.contains(event.type)
        let streamIsKey = streamWindowIsKey
        let isOurs = streamIsKey || isBackgroundPointerEvent
        guard isOurs else { return event }

        // This event is swallowed before the inactive view receives AppKit's
        // cursor-update callback. Re-hide after physical events because
        // `setHiddenUntilMouseMoves` deliberately expires on that movement.
        //
        // Rate-limited hard. It reaches `SLSObscureCursor`, which blocks this
        // thread until WindowServer answers, and WindowServer is the process
        // compositing the stream. Two profiles put a fifth of all active
        // main-thread time inside this one call. One call per frame is not
        // enough of a limit: the events driving it already arrive at about 60
        // Hz, so a 16 ms limit never binds.
        //
        // The transparent cursor rect on the video view is what actually keeps
        // the pointer invisible over the stream, and unlike this it costs
        // nothing per event. This remains as a backstop for the window-server
        // hide expiring, which is a state that lasts until the next re-arm, so
        // a quarter second between re-arms is enough.
        if isBackgroundPointerEvent {
            let now = ProcessInfo.processInfo.systemUptime
            // Also the watch's "the pointer is still here" signal: AppKit only
            // delivers this while the pointer is over one of this app's
            // windows, which is what the watch would otherwise ask the window
            // server.
            lastBackgroundPointerEvent = now
            if now - lastCursorObscure >= Self.cursorObscureInterval {
                lastCursorObscure = now
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }

        // The one place a click is not that request: the band the title bar
        // occupies. A hover capture's pointer is loose, so it can be resting on
        // the window's own drag surface, and the click there is for the window.
        // Give the pointer and the click back rather than sending a press into
        // Windows from what the user is looking at as a title bar.
        if isBackgroundPointerEvent,
           Self.pointerDownEventTypes.contains(event.type),
           pointerIsInTitleBarBand() {
            releaseBackgroundHoverCapture(reason: "title-bar-click",
                                          whileButtonIsDown: true)
            return event
        }

        // Hover owns only the pointer until the user clicks. That click is an
        // explicit request for the ordinary focused stream: promote before
        // forwarding the button so its matching release and later keys follow
        // the full-capture path.
        if isBackgroundPointerEvent,
           Self.pointerDownEventTypes.contains(event.type) {
            capturesPointerWithoutKeyWindow = false
            // From here the cursor is parked and hidden by a key window, so
            // the pointer cannot leave on its own and the watch has nothing
            // left to notice.
            stopBackgroundPointerWatch()
            lastBackgroundPointerEvent = nil
            lastLoosePointerMotionTimestamp = nil
            onBackgroundCapturePromotionRequest?()
        }

        // Acquisition normally resolves in one control round trip. Swallow a
        // pointer event that lands in that gap so AppKit cannot activate and
        // raise the stream before the host has acknowledged ownership.
        if isBackgroundPointerEvent, !isCapturing {
            return nil
        }

        let isKeyEvent = event.type == .keyDown || event.type == .keyUp
        let bound = isKeyEvent ? boundAction(for: event) : nil

        // Global macOS hotkeys stay enabled during ordinary capture. Turning
        // all of them off made raw F11 possible, but also disabled brightness,
        // Mission Control and Command-Tab. Control and Globe/Fn are the two
        // modifiers whose shortcuts are deliberately destined for Windows;
        // their flagsChanged arrives before the arrow or function key, so the
        // narrow grab can be installed in time and removed as soon as the
        // modifier comes up.
        //
        // Only for events aimed at the stream window. A background hover
        // capture claims pointer events while another application keeps the
        // keyboard, so a Control or Globe held for that application would
        // disable every macOS hotkey on the strength of a mouse move whose key
        // events this controller never sees and so can't release it for.
        if isCapturing, streamIsKey {
            updateSystemShortcutCapture(for: event.modifierFlags)
        }

        // Command-Tab is always the Mac application switcher. If AppKit hands
        // the event to the local monitor before the window server claims it,
        // release remote state and the temporary shortcut grab first, then
        // return this same event for macOS to finish handling.
        if isCapturing, isKeyEvent, event.keyCode == Self.tabKeyCode,
           event.modifierFlags.contains(.command) {
            stopCapture()
            return event
        }

        // The release chord toggles, and is swallowed whether or not it is
        // capturing at the time. It used to be read only while capturing, so
        // once capture had lapsed the chord fell through to the app and the
        // key repeat typed its own letter across whatever held focus.
        if bound == .releaseCapture {
            if event.type == .keyDown, !event.isARepeat {
                if isCapturing { stopCapture() } else { startCaptureFromKeyboard() }
            }
            // Swallow the chord's own key-up and repeats too, or the letter
            // still arrives.
            return nil
        }

        // The pointer-mode override chord toggles the same way, captured or
        // not, and is swallowed whole for the same reason: a chord that fell
        // through would type its own letter.
        if bound == .overridePointerMode {
            if event.type == .keyDown, !event.isARepeat {
                togglePointerModeOverride()
            }
            return nil
        }

        // The fullscreen toggle belongs to the stream window, captured or not.
        // It is handled here because captured key events otherwise go to the
        // host and never reach AppKit's fullscreen command.
        //
        // Globe-F only. Control-Command-F was let through as well until it
        // turned out to have stopped being the macOS default before the version
        // Serval targets, so all it did was take a chord away from the host and
        // from bindings to protect a shortcut the system no longer uses. Globe
        // arrives as the function modifier. Match key-up on F alone once the
        // chord is down, because Globe can come up before F does.
        let beginsFullscreenChord = isKeyEvent
            && event.keyCode == Self.fullscreenKeyCode
            && event.type == .keyDown
            && event.modifierFlags.contains(.function)
            && !event.modifierFlags.contains(.command)
        if isKeyEvent, event.keyCode == Self.fullscreenKeyCode,
           beginsFullscreenChord || fullscreenChordIsDown {
            systemShortcuts.release()
            if beginsFullscreenChord, !event.isARepeat, !fullscreenChordIsDown {
                fullscreenChordIsDown = true
                onFullscreenToggle?()
            } else if event.type == .keyUp {
                fullscreenChordIsDown = false
            }
            return nil
        }

        let commandShiftOnly = event.modifierFlags
            .intersection([.command, .shift, .option, .control]) == [.command, .shift]

        let beginsStatsChord = isKeyEvent
            && event.keyCode == Self.statsOverlayKeyCode
            && event.type == .keyDown
            && commandShiftOnly
            && onStatsOverlayToggle != nil
        if isKeyEvent, event.keyCode == Self.statsOverlayKeyCode,
           beginsStatsChord || statsOverlayChordIsDown {
            if beginsStatsChord, !event.isARepeat, !statsOverlayChordIsDown {
                statsOverlayChordIsDown = true
                onStatsOverlayToggle?()
            } else if event.type == .keyUp {
                statsOverlayChordIsDown = false
            }
            return nil
        }

        let beginsMicChord = isKeyEvent
            && event.keyCode == Self.microphoneKeyCode
            && event.type == .keyDown
            && commandShiftOnly
            && onMicrophoneToggle != nil
        if isKeyEvent, event.keyCode == Self.microphoneKeyCode,
           beginsMicChord || microphoneChordIsDown {
            if beginsMicChord, !event.isARepeat, !microphoneChordIsDown {
                microphoneChordIsDown = true
                onMicrophoneToggle?()
            } else if event.type == .keyUp {
                microphoneChordIsDown = false
            }
            return nil
        }

        // A function-row key without the physical Globe/Fn modifier retains
        // the action printed on the key. It normally never reaches this monitor
        // because macOS claims it first, but passing it through here keeps the
        // rule correct under either keyboard preference.
        if isKeyEvent, Self.functionRowKeyCodes.contains(event.keyCode),
           !event.modifierFlags.contains(.function) {
            return event
        }

        // Leaving the stream and quitting do not take effect on a keystroke
        // while a stream is running. Both sit next to chords a game uses, so
        // they get pressed by accident, and neither is undoable. The app turns
        // these into a hold.
        if isStreaming, isKeyEvent, event.type == .keyDown, let bound, bound.isHeld {
            // The auto-repeat is swallowed rather than reported. The app blocks
            // on the hold from inside this callback, so by the time a repeat
            // could be read the answer is already known, and reporting one
            // would start a second hold on top of the first. Reporting it is
            // what used to fire the action mid-hold with the chord still down.
            if !event.isARepeat { beginHeldAction(bound, macKeyCode: event.keyCode) }
            return nil
        }

        if !isCapturing {
            // Escape never reaches AppKit while a stream window is on screen,
            // captured or not. AppKit treats it as cancel and drops out of
            // fullscreen, and Windows wants it. Globe-F above is the way out.
            if isKeyEvent, event.keyCode == Self.escapeKeyCode { return nil }
            // Command combinations stay with the app so the menu bar keeps
            // working: Command-Q, Command-W and Command-comma all have to
            // survive an uncaptured stream window.
            if isKeyEvent, event.modifierFlags.contains(.command) { return event }
            // Every other key is swallowed rather than left to reach a
            // responder that does not exist, which is what made the Mac beep
            // once per keystroke.
            if isKeyEvent || event.type == .flagsChanged { return nil }
            return event
        }

        // The editing chords are handled before ordinary key forwarding, so
        // Command-C, V, X, Z and Y become the Control chords Windows knows
        // rather than reaching it as Windows-key combinations. Control-C,
        // Control-V and Control-X take the same route so paste consults the
        // clipboard exactly once however the user pressed it.
        if handleEditingShortcut(event) {
            return nil
        }

        switch event.type {
        case .keyDown:
            return handleKey(event, pressed: true)
        case .keyUp:
            return handleKey(event, pressed: false)
        case .flagsChanged:
            return handleFlagsChanged(event)
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let handled = handleMouseMoved(event)
            // Pointer-only background capture still needs the inactive video
            // view to receive passive motion after this monitor forwards it.
            // That post-dispatch callback is where AppKit accepts the view's
            // transparent cursor. Mouse movement cannot activate or reorder a
            // window, so passing only this event back is safe.
            return isBackgroundPointerEvent ? event : handled
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return handleMouseButton(event, pressed: true)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return handleMouseButton(event, pressed: false)
        case .scrollWheel:
            return handleScroll(event)
        case .magnify:
            return handleMagnify(event)
        default:
            return event
        }
    }

    private func handleKey(_ event: NSEvent, pressed: Bool) -> NSEvent? {
        // The release chord is handled before this, in `handle`, so that it
        // works whether or not capture is on.
        //
        // Held keys repeat as further key-down events, which is what a host
        // expects to see, so repeats are forwarded rather than filtered.
        let mask = CChar(bitPattern: KeyboardEventTranslator.modifierMask(from: event.modifierFlags))
        if pressed {
            rearmWithheldModifiers(for: event.modifierFlags)
            flushWithheldModifiers(mask: mask)
        }
        if let code = KeyboardEventTranslator.windowsKeyCode(forMacKeyCode: event.keyCode) {
            sendKeyboardEvent(
                code,
                CChar(pressed ? KEY_ACTION_DOWN : KEY_ACTION_UP),
                mask
            )
            if pressed {
                pressedKeys.insert(code)
            } else {
                pressedKeys.remove(code)
            }
        }
        // Swallowed either way. A key with no counterpart on the host is still
        // a key the user pressed at a captured window, and letting it fall
        // through would fire a menu shortcut behind the stream.
        return nil
    }

    private func handleFlagsChanged(_ event: NSEvent) -> NSEvent? {
        let mask = CChar(bitPattern: KeyboardEventTranslator.modifierMask(from: event.modifierFlags))
        for change in keyboard.modifierChanges(to: event.modifierFlags) {
            // Caps Lock is a toggle, not a held modifier, and the two operating
            // systems disagree about what a transition means. macOS reports the
            // flag appearing and disappearing; Windows flips its own state on
            // the key *down* and ignores the release entirely.
            //
            // Forwarding those transitions literally therefore only ever
            // half-worked: turning Caps Lock on sent a press and toggled the
            // host on, turning it off sent a release the host discarded, and
            // the press after that toggled the host off. One press to enable,
            // two to disable. A complete press for every transition in either
            // direction makes one physical press one toggle on both machines.
            if change.keyCode == Self.capsLockKeyCode {
                sendKeyboardEvent(change.keyCode, CChar(KEY_ACTION_DOWN), mask)
                sendKeyboardEvent(change.keyCode, CChar(KEY_ACTION_UP), mask)
                continue
            }

            let outcome: WithheldModifier.Outcome? = switch change.keyCode {
            case Self.windowsKeyCode:
                // The setting decides what a bare Command tap means: a normal
                // Windows-key tap, or no remote input at all.
                windowsKey.receive(change.keyCode, pressed: change.pressed,
                                   tapsOnBareRelease: !suppressesStartMenu)
            case Self.altKeyCode:
                // Sent on the press, so a game sees Alt held on its own. A bare
                // Option tap keeps meaning what a bare Alt means on Windows,
                // which is to focus the menu bar. Only a press a translated
                // chord took back has its release absorbed.
                altKey.receive(change.keyCode, pressed: change.pressed,
                               tapsOnBareRelease: true)
            default:
                nil
            }

            switch outcome {
            case .absorb:
                continue
            case .tap:
                sendKeyboardEvent(change.keyCode, CChar(KEY_ACTION_DOWN), 0)
                sendKeyboardEvent(change.keyCode, CChar(KEY_ACTION_UP), 0)
                continue
            case .forward, nil:
                break
            }

            sendKeyboardEvent(
                change.keyCode,
                CChar(change.pressed ? KEY_ACTION_DOWN : KEY_ACTION_UP),
                mask
            )
        }
        return nil
    }

    /// Enables the window-server grab only while a modifier whose system
    /// shortcuts belong to the host is physically held.
    private func updateSystemShortcutCapture(for flags: NSEvent.ModifierFlags) {
        guard isCapturing else {
            systemShortcuts.release()
            return
        }
        if flags.contains(.control) || flags.contains(.function) {
            systemShortcuts.engage()
        } else {
            systemShortcuts.release()
        }
    }

    /// Sends the held-back modifier presses, now that something else has been
    /// pressed with them. Ordering matters: the host has to see a modifier go
    /// down before the key it modifies.
    private func flushWithheldModifiers(mask: CChar) {
        if let keyCode = windowsKey.flush() {
            sendKeyboardEvent(keyCode, CChar(KEY_ACTION_DOWN), mask)
        }
        if let keyCode = altKey.flush() {
            sendKeyboardEvent(keyCode, CChar(KEY_ACTION_DOWN), mask)
        }
    }

    /// Puts Alt back down for a pointer event, when a translated chord took it
    /// off the host and Option is still held.
    ///
    /// Alt-click and Alt-drag are real: orbit in a 3D application, sample in an
    /// editor, Alt-scroll to zoom. None of them presses a key, so without this
    /// an Option-Left in the same hold would leave the gesture without Alt.
    ///
    /// Option only. Command stays key-only, because Win-click means nothing on
    /// Windows and flushing it here would put a Windows-key press on the host
    /// whose release could then land with only a click in between.
    ///
    /// Costs an optional read on a path that runs a few times a second at
    /// most. Mouse *motion* deliberately does not call this: it is the one
    /// genuinely hot path, and Option held over bare movement with no button
    /// and no wheel is not a gesture anything uses.
    private func flushWithheldAlt(for flags: NSEvent.ModifierFlags) {
        guard flags.contains(.option) else { return }
        altKey.rearm(Self.altKeyCode)
        guard let keyCode = altKey.flush() else { return }
        let mask = CChar(bitPattern: KeyboardEventTranslator.modifierMask(from: flags))
        sendKeyboardEvent(keyCode, CChar(KEY_ACTION_DOWN), mask)
    }

    /// Re-arms a modifier whose press was thrown away, when it is still
    /// physically held and something that is not a translated chord is now
    /// being pressed with it.
    ///
    /// Command-C followed by Command-E in one hold should still be Win-E, and
    /// Option-Left followed by Option-F4 should still be Alt-F4. The re-armed
    /// press is sent by the flush below, and its release then pairs with it.
    private func rearmWithheldModifiers(for flags: NSEvent.ModifierFlags) {
        if flags.contains(.command) { windowsKey.rearm(Self.windowsKeyCode) }
        if flags.contains(.option) { altKey.rearm(Self.altKeyCode) }
    }

    /// Whether the host actually has a withheld modifier down right now.
    ///
    /// Command or Option being physically held is not the same thing. Command's
    /// press is held back until another key arrives, and a translated chord
    /// takes either one back, so in those states the host has nothing to
    /// release.
    private func hostHolds(_ keyCode: Int16) -> Bool {
        // Caps Lock is never down as far as the host is concerned: every
        // transition is sent as a complete press, so there is nothing to
        // release and nothing to lift out of a chord's way.
        guard keyCode != Self.capsLockKeyCode else { return false }
        let state: WithheldModifier? = switch keyCode {
        case Self.windowsKeyCode: windowsKey
        case Self.altKeyCode: altKey
        default: nil
        }
        guard let state else { return true }
        return state.isOnTheHost
            && keyboard.downModifierKeyCodes.contains(keyCode)
    }

    /// Takes Alt or the Windows key off the host for a translated chord. It
    /// stays off until an ordinary key or a click in the same hold re-arms it.
    ///
    /// A press still held back is thrown away unsent. A press the host already
    /// has is released behind ``menuMaskKeyCode``: Alt's press was sent the
    /// moment Option went down, and a release straight after it reads as a
    /// bare tap that focuses the menu bar. The Windows key gets the same
    /// treatment when an earlier chord in the hold, like Win-E, put it on the
    /// host; left there, it would stay down after Command came up.
    private func takeModifierAway(_ keyCode: Int16) {
        if hostHolds(keyCode) {
            sendKeyboardEvent(Self.menuMaskKeyCode, CChar(KEY_ACTION_DOWN), 0)
            sendKeyboardEvent(Self.menuMaskKeyCode, CChar(KEY_ACTION_UP), 0)
            sendKeyboardEvent(keyCode, CChar(KEY_ACTION_UP), 0)
        }
        switch keyCode {
        case Self.windowsKeyCode: windowsKey.consume()
        case Self.altKeyCode: altKey.consume()
        default: break
        }
    }

    private func handleMouseMoved(_ event: NSEvent) -> NSEvent? {
        switch pointerPipeline.configuration.pointerMode {
        case .relative:
            var deltaX = event.deltaX
            var deltaY = event.deltaY
            // CGWarp does not emit a mouse event, but WindowServer includes
            // the cursor-position discontinuity in the next physical event's
            // relative delta. Remove exactly that known discontinuity and keep
            // any real movement bundled into the same event. A zero-delta
            // event cannot contain the warp and leaves the rebase armed.
            //
            // It is claimed only by an event that plausibly carries it.
            // Subtracting it from whatever arrived next was how a 16 ms
            // clipped-cursor sample during a Windows title-bar drag turned into
            // a several-hundred-point jump: see
            // ``RelativeMotionRebase/isCarried(byDeltaX:deltaY:)``.
            //
            // Geometry is asked before the clock, because the warp rides the
            // next physical event whenever that event arrives and the gesture
            // this exists for puts a person in the middle of it: let go of a
            // Windows title bar, watch nothing move, then nudge the mouse. The
            // nudge is the carrying event and it is a pause older than any
            // event bucket by the time it lands. Asking the clock first threw
            // the debt away and forwarded the warp whole. A session tape has it
            // exactly: `relative-rebase expired debt=(-123.9,29.6)`, and the
            // host cursor moved -9654 of 65535 units across an 855-point
            // viewport on a 2-point movement, which is that debt and nothing
            // else. Age now only discards a debt the arriving sample is
            // demonstrably not carrying.
            if let rebase = relativeMotionRebase,
               deltaX != 0 || deltaY != 0 {
                if rebase.isCarried(byDeltaX: deltaX, deltaY: deltaY) {
                    relativeMotionRebase = nil
                    deltaX -= rebase.deltaX
                    deltaY -= rebase.deltaY
                    cursorSync.note("relative-rebase consumed raw=(\(event.deltaX),\(event.deltaY)) debt=(\(rebase.deltaX),\(rebase.deltaY)) forwarded=(\(deltaX),\(deltaY))")
                } else if uptime - relativeMotionRebaseArmedAt > RelativeMotionRebase.claimableSeconds {
                    relativeMotionRebase = nil
                    cursorSync.note("relative-rebase expired debt=(\(rebase.deltaX),\(rebase.deltaY))")
                } else {
                    cursorSync.note("relative-rebase held raw=(\(event.deltaX),\(event.deltaY)) debt=(\(rebase.deltaX),\(rebase.deltaY))")
                }
            }
            // A transport change that waited for this movement's predecessor
            // to end is taken now, before this sample is routed, so the whole
            // of the new movement goes out under one law.
            if let installed = deferredMotionPathTransport,
               event.timestamp - lastRelativeMotionEventTime >= Self.motionPauseSeconds,
               pressedMouseButtons.isEmpty,
               windowServerPressedMouseButtons == 0 {
                reconcileCursorSyncMotionChange(
                    previouslyUsedNormalizedMotion: installed)
                publishPointerPolicy()
            }
            if deltaX != 0 || deltaY != 0 {
                lastRelativeMotionEventTime = event.timestamp
            }
            // A loose pointer's own position outranks the normalized
            // accumulator after an event gap, once this event's movement is
            // included on both sides of the comparison.
            if realignedLoosePointer(after: event,
                                     deltaX: deltaX,
                                     deltaY: deltaY) {
                return nil
            }
            // GameController sent this movement as game motion before the
            // transport left it. The main thread was behind, so the event is
            // only arriving now, & sending it again under the new transport
            // is the same distance twice in two units.
            if gameControllerSilence.hasCovered(event.timestamp),
               pointerTransport != .ordinary {
                return nil
            }
            // A blocked fullscreen edge keeps local capture alive while a new
            // host ownership generation is acknowledged. Falling through here
            // would send these samples as ordinary relative motion, then the
            // acknowledgement's endpoint seed would pull the cursor back to
            // the edge it just left. Retain the samples and replay them through
            // the resumed transport instead.
            if deferMotionDuringBlockedEdgeReacquire(
                deltaX: deltaX, deltaY: deltaY, event: event) {
                return nil
            }
            // A visible unrestricted desktop uses a normalized client cursor.
            // Hidden, clipped, fullscreen, unknown, and suppressed states fall
            // through to the unchanged relative path below for Raw Input.
            if handleCursorSynchronizedRelativeMotion(
                deltaX: deltaX, deltaY: deltaY) {
                return nil
            }
            // From here the sample is game motion, & game motion is device
            // counts from either source. The accelerated delta above stands in
            // only for an event that carries no counts.
            if let counts = Self.unacceleratedMotion(of: event) {
                deltaX = counts.deltaX
                deltaY = counts.deltaY
            }
            // The ordinary relative packet, and the edge decision in front of
            // it, belong to the router. It answers from one atomic word instead
            // of from this actor's state, which is what lets a delta arriving on
            // another thread take the same decision without a scheduling hop.
            // Everything the router does not own comes straight back here and
            // runs the chain below unchanged.
            let appKitStarted = appKitTiming.begin()
            let outcome = submitGameMotion(deltaX: deltaX,
                                           deltaY: deltaY,
                                           eventTime: event.timestamp)
            appKitTiming.finish(appKitStarted)
            // Drained whatever that outcome was. When this sample raised the
            // crossing, this is it being completed. When another source raised
            // it, this event is the wake-up, because the NSEvent monitor never
            // stops and the same physical movement always produces one of these
            // within a frame. With nothing to drain it costs one relaxed
            // exchange and no allocation.
            if let crossing = motionRouter.takePendingEdgeCrossing() {
                if completeEdgeCrossing(crossing) {
                    return nil
                }
                // No handoff, so the outward motion the router held back for
                // it is ordinary motion: this sample's, & every delta's that
                // another source raised a crossing with since the last drain.
                motionRouter.sendWithheldMotion()
            }
            if outcome == .sent || outcome == .crossedEdge {
                // Step 5 runs on this path too. It is the bout detector for the
                // macOS 26 straggler throttle, and a sample the router sent is
                // exactly as capable of being a straggler as one this actor
                // sent. See ``countStaleMotionStraggler(_:)``.
                countStaleMotionStraggler(event)
                return nil
            }
            // The host reports its native cursor at 60 Hz. Once a report from
            // this ownership generation says the cursor is at an edge, this
            // physical delta is a fresher statement of outward intent than
            // waiting for GetCursorPos to move again. Windows clamps the cursor
            // at the display boundary, so that next sampled position may never
            // change at all. Release from the exact host-reported point now;
            // the reliable host edge packet remains the fallback when it wins
            // the race. This gives relative mode the same immediate final step
            // absolute mode gets from its associated Mac cursor.
            if releaseAtTrackedRelativeEdge(deltaX: deltaX, deltaY: deltaY) {
                return nil
            }
            countStaleMotionStraggler(event)
            // A source other than AppKit is authoritative, so this sample has
            // already been delivered by whoever produced it and this copy of it
            // is here for the four steps above and nothing else. Sending it as
            // well is the one way two deltas for one physical movement reach the
            // host.
            guard outcome != .ignored else { return nil }
            pointerPipeline.handleRelativeMotion(deltaX: deltaX,
                                                  deltaY: deltaY)
        case .absolute:
            guard let eventWindow = event.window ?? window,
                  let viewport = resolvedMotionViewport(),
                  viewport.width > 0, viewport.height > 0 else {
                return nil
            }
            // NSHostingView is flipped. Screen coordinates restore AppKit's
            // bottom-left origin so PointerPositionSample flips Y exactly once.
            let point = eventWindow.convertPoint(toScreen: event.locationInWindow)
            _ = pointerPipeline.handleAbsolutePosition(
                appKitX: point.x - viewport.minX,
                appKitY: point.y - viewport.minY,
                referenceWidth: viewport.width,
                referenceHeight: viewport.height)
            // In absolute mode this associated Mac cursor is the source of the
            // Windows position. Hand it back locally on the first event beyond
            // the video instead of waiting for the host to rediscover the same
            // edge and returning a delayed coordinate.
            if !viewport.contains(point) {
                _ = releaseAtLocalAbsoluteEdge(at: point, viewport: viewport)
            }
        }
        return nil
    }

    private func handleMouseButton(_ event: NSEvent, pressed: Bool) -> NSEvent? {
        if pressed { flushWithheldAlt(for: event.modifierFlags) }
        if let button = MouseEventTranslator.buttonCode(for: event.buttonNumber) {
            sendMouseButtonEvent(CChar(pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE),
                                 button)
            if pressed {
                pressedMouseButtons.insert(button)
            } else {
                pressedMouseButtons.remove(button)
            }
        }
        // A transport change held back for the duration of a drag is applied as
        // soon as the gesture ends, rather than waiting for the host's next
        // position report — which, on an idle cursor, is half a second away.
        if let installedMotion = deferredMotionPathTransport,
           pressedMouseButtons.isEmpty,
           windowServerPressedMouseButtons == 0 {
            reconcileCursorSyncMotionChange(
                previouslyUsedNormalizedMotion: installedMotion)
        }
        // A held button is what stops an edge handoff, so the published edge
        // set has to move with the button and not with the next host report.
        // Published even for a button with no host code, because
        // `windowServerPressedMouseButtons` counts it whether Windows does or
        // not.
        publishPointerPolicy()
        return nil
    }

    private func handleScroll(_ event: NSEvent) -> NSEvent? {
        flushWithheldAlt(for: event.modifierFlags)
        // A wheel's notch count is the event's raw delta, which acceleration
        // doesn't scale. Axis 1 is vertical. A trackpad's deltas are already
        // the distance, so its events aren't asked.
        var wheelCountHorizontal = 0.0
        var wheelCountVertical = 0.0
        if !event.hasPreciseScrollingDeltas, let source = event.cgEvent {
            wheelCountVertical = source.getDoubleValueField(.scrollWheelEventRawDeltaAxis1)
            wheelCountHorizontal = source.getDoubleValueField(.scrollWheelEventRawDeltaAxis2)
        }
        pointerPipeline.handleScroll(
            horizontal: event.scrollingDeltaX,
            vertical: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas,
            phase: Self.gesturePhase(event.phase),
            momentumPhase: Self.gesturePhase(event.momentumPhase),
            wheelCountHorizontal: wheelCountHorizontal,
            wheelCountVertical: wheelCountVertical)
        return nil
    }

    private func handleMagnify(_ event: NSEvent) -> NSEvent? {
        flushWithheldAlt(for: event.modifierFlags)
        pointerPipeline.handleMagnify(event.magnification)
        return nil
    }

    private static func gesturePhase(_ phase: NSEvent.Phase) -> PointerGesturePhase {
        if phase.contains(.cancelled) { return .cancelled }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.began) { return .began }
        if phase.contains(.changed) { return .changed }
        return .none
    }

    // MARK: - Editing shortcuts

    /// Handles a captured editing chord, or returns false to leave the event to
    /// the ordinary key path.
    ///
    /// Returns true when the event was claimed, which the caller answers by
    /// swallowing it. A claimed chord is claimed on the way down, through its
    /// repeats, and on the way up, so its own key never reaches the host as
    /// itself.
    private func handleEditingShortcut(_ event: NSEvent) -> Bool {
        guard translatesEditingShortcuts else { return false }
        guard event.type == .keyDown || event.type == .keyUp else { return false }

        guard let shortcut = EditingShortcut.matching(event) else {
            // A chord that is down still owns its key-up, which usually arrives
            // with the modifiers already released.
            guard let held = heldEditingShortcut,
                  event.keyCode == held.macKeyCode else { return false }
            if event.type == .keyUp { heldEditingShortcut = nil }
            return true
        }

        guard event.type == .keyDown else {
            heldEditingShortcut = nil
            return true
        }

        if event.isARepeat || heldEditingShortcut != nil {
            // Moving, selecting and deleting a word repeat; the clipboard three
            // do not. See ``EditingShortcut/repeatsWhileHeld``.
            if event.isARepeat, shortcut.repeatsWhileHeld,
               heldEditingShortcut?.macKeyCode == shortcut.macKeyCode {
                performEditingChord(shortcut)
                return true
            }
            // A fresh press swallowed because a *different* chord is still
            // recorded as held. That means an earlier chord's key-up never
            // arrived, and the record is stale rather than real: this press did
            // nothing at all, which is the reported "sometimes the chord does
            // not work". Log it, then take the press instead of dropping it.
            if !event.isARepeat, let held = heldEditingShortcut,
               held.macKeyCode != shortcut.macKeyCode {
                ServalLog.failure(.editingChordStale, String(
                    format: "editing chord %02X claimed while %02X was still recorded as held; taking the new one",
                    shortcut.macKeyCode, held.macKeyCode))
                heldEditingShortcut = nil
            } else {
                return true
            }
        }
        heldEditingShortcut = shortcut

        // The modifier that carried this chord must not arrive as itself: this
        // is a key it is not allowed to modify. Take its press back, which
        // also marks the matching release, so letting go afterwards can
        // neither open the Start menu nor focus the Windows menu bar.
        switch shortcut.source {
        case .command: takeModifierAway(Self.windowsKeyCode)
        case .option: takeModifierAway(Self.altKeyCode)
        // Control is a modifier Windows wants and already has. Nothing was
        // held back and nothing needs throwing away.
        case .control: break
        }

        lastEditingEventTimestamp = event.timestamp
        performEditingChord(shortcut)
        return true
    }

    /// The `copy:`, `cut:`, `paste:`, `undo:`, `redo:` and `selectAll:`
    /// responder route.
    ///
    /// AppKit matches Edit-menu key equivalents inside `sendEvent:`, and a
    /// local monitor that claims the event runs first and stops it getting
    /// there, so in practice these two routes are already exclusive. "In
    /// practice" is not a guarantee to build a clipboard on, so both routes
    /// reach ``performEditingChord(_:)`` and this one refuses a keystroke the
    /// monitor has already acted on. The comparison is on the AppKit event
    /// timestamp, which is the one thing both routes see of the same physical
    /// key press.
    ///
    /// - Returns: Whether the operation was performed here. False means the
    ///   captured route already did it, or that capture is not on and the
    ///   shortcut belongs to macOS.
    @discardableResult
    public func performEditingShortcut(_ operation: EditingShortcut.Operation,
                                       eventTimestamp: TimeInterval?) -> Bool {
        guard translatesEditingShortcuts, isCapturing else { return false }
        if let eventTimestamp, eventTimestamp == lastEditingEventTimestamp {
            return false
        }
        lastEditingEventTimestamp = eventTimestamp
        performEditingChord(EditingShortcut(operation.windowsChord,
                                            source: .command,
                                            macKeyCode: 0,
                                            operation: operation))
        return true
    }

    /// The one implementation both routes reach.
    private func performEditingChord(_ shortcut: EditingShortcut) {
        guard shortcut.operation == .paste else {
            // Everything else goes straight through. Copy and cut update the
            // Windows clipboard when the target application answers, and the
            // host's clipboard listener publishes the result from there; the
            // rest have nothing to do with the clipboard at all.
            //
            // Two of them are a pair: deleting to the start or the end of a
            // line is a selection and then a delete on Windows. Each call is
            // self-contained, so the Shift the selection borrows is given back
            // before the delete is sent.
            if let preceding = shortcut.precedingChord {
                sendWindowsChord(preceding)
            }
            sendWindowsChord(shortcut.windowsChord)
            return
        }

        switch clipboardPasteDecision?() ?? .sendNow {
        case .sendNow:
            sendWindowsChord(shortcut.windowsChord)
        case .wait:
            // Swallowed whole. The coordinator injects one complete paste once
            // the item is applied, or shows a failure and injects nothing.
            break
        }
    }

    /// Sends one self-contained Windows chord.
    ///
    /// Self-contained is the requirement, not a nicety: this runs both from a
    /// captured keystroke and, seconds later, from the clipboard coordinator
    /// when a deferred paste is finally ready. By then the user may have let go
    /// of everything or picked up a different modifier, so the host is driven
    /// to exactly the modifiers this chord wants and put back where it was.
    /// Every press sent here has its release sent here.
    ///
    /// ### Why this still lifts modifiers at all
    ///
    /// Command and Option don't step aside and come back. Whatever of them the
    /// host has down is taken off for good by ``takeModifierAway(_:)``, behind
    /// the mask key. A press put back after the chord would go up later with
    /// nothing in between, which Windows reads as a bare Alt tap or a
    /// Start-menu press.
    ///
    /// Shift cannot be handled that way. It has to be down continuously for
    /// the capital letters somebody is typing, so it is sent as it happens and
    /// this is the only place it can be moved. Exactly one chord needs it
    /// moved: Shift-Command-Z is the Mac's redo and Control-Y is Windows', and
    /// Control-Shift-Y is not the same thing. Control is never lifted, because
    /// no chord matches with Control held alongside something else.
    ///
    /// The order matters. What the chord does not want is released *before*
    /// what it does want is pressed, and restored afterwards in the mirror
    /// order, so a modifier the user is physically holding never goes
    /// down-then-up on its own.
    func sendWindowsChord(_ chord: EditingShortcut.WindowsChord) {
        // A captured chord has already done this for its own modifier. A
        // deferred paste lands whenever the host is ready, over whatever the
        // user holds by then.
        for keyCode in [Self.windowsKeyCode, Self.altKeyCode] where hostHolds(keyCode) {
            takeModifierAway(keyCode)
        }
        // What the *host* has down, which is not what this Mac has down: a
        // withheld or consumed press never travelled, so releasing it here
        // would send a release Windows never saw a press for.
        let held = keyboard.downModifierKeyCodes.filter {
            Self.displaceableModifiers.contains($0) && hostHolds($0)
        }
        var wanted: [Int16] = []
        if chord.control { wanted.append(Self.controlKeyCode) }
        if chord.shift { wanted.append(Self.shiftKeyCode) }

        let displaced = held.filter { !wanted.contains($0) }
        let borrowed = wanted.filter { !held.contains($0) }

        var bits: UInt8 = 0
        if chord.control { bits |= UInt8(MODIFIER_CTRL) }
        if chord.shift { bits |= UInt8(MODIFIER_SHIFT) }
        let mask = CChar(bitPattern: bits)

        for modifier in displaced {
            sendKeyboardEvent(modifier, CChar(KEY_ACTION_UP), 0)
        }
        for modifier in borrowed {
            sendKeyboardEvent(modifier, CChar(KEY_ACTION_DOWN), mask)
        }
        sendKeyboardEvent(chord.keyCode, CChar(KEY_ACTION_DOWN), mask)
        sendKeyboardEvent(chord.keyCode, CChar(KEY_ACTION_UP), mask)
        for modifier in borrowed.reversed() {
            sendKeyboardEvent(modifier, CChar(KEY_ACTION_UP), 0)
        }
        for modifier in displaced.reversed() {
            sendKeyboardEvent(modifier, CChar(KEY_ACTION_DOWN), 0)
        }
    }

    /// Injects the paste a swallowed chord did not send. The clipboard
    /// coordinator calls this once its item is on the host.
    public func injectClipboardPaste() {
        guard isCapturing else { return }
        sendWindowsChord(EditingShortcut.Operation.paste.windowsChord)
    }

    /// `VK_LCONTROL` and `VK_LSHIFT`, the codes ``KeyboardEventTranslator``
    /// sends for either Control and either Shift key.
    private static let controlKeyCode: Int16 = 0xA2
    private static let shiftKeyCode: Int16 = 0xA0

    // MARK: - Bindings

    /// The action a key event fires, or nil if nothing is bound to it.
    ///
    /// Exact modifiers, not a superset: ⌘U fires the release chord and ⇧⌘U
    /// goes to the host, the same way a menu key equivalent works.
    ///
    /// Two actions can share a chord while Settings is still showing the
    /// conflict. The lowest raw value wins, which is the pick
    /// ``InputBindings/action(for:hostID:)`` makes, so the message Settings
    /// shows and the action the keystroke runs name the same one. Dictionary
    /// order isn't stable between launches, and `first` would have chosen a
    /// different action each time, including the held quit.
    func boundAction(for event: NSEvent) -> InputActionID? {
        let chord = KeyChord(macKeyCode: event.keyCode,
                             modifiers: Self.modifiers(from: event.modifierFlags))
        var match: InputActionID?
        for (action, bound) in bindings where bound == chord {
            if let current = match, current.rawValue <= action.rawValue { continue }
            match = action
        }
        return match
    }

    static func modifiers(from flags: NSEvent.ModifierFlags) -> ModifierSet {
        ModifierSet(flags)
    }

    // MARK: - State

    private var keyboard = KeyboardEventTranslator()
    /// Non-modifier keys whose down event reached the host and whose up event
    /// has not. Cleared with synthetic releases whenever capture ends.
    private var pressedKeys = Set<Int16>()
    /// Mouse buttons whose press reached the host and whose release has not.
    private var pressedMouseButtons = Set<Int32>()
    /// Command, held back until something is pressed with it, and Option, sent
    /// at once. A translated chord takes either back.
    private var windowsKey = WithheldModifier(holdsPressBack: true)
    private var altKey = WithheldModifier(holdsPressBack: false)
    /// The editing chord whose key is physically down, so its repeats and its
    /// key-up are claimed too. The key-up usually arrives with the modifier
    /// already released, which is why it is matched on the key alone.
    private var heldEditingShortcut: EditingShortcut?
    /// The AppKit timestamp of the keystroke the captured route last acted on,
    /// so the responder route cannot act on the same one again.
    private var lastEditingEventTimestamp: TimeInterval?
    /// True from the first Globe-F down until F comes up, so repeats and a
    /// modifier-less key-up cannot leak to the host.
    private var fullscreenChordIsDown = false
    private var statsOverlayChordIsDown = false
    private var microphoneChordIsDown = false
    private var pointerPipeline = PointerInputPipeline()
    /// What ``pointerConfiguration`` was set to, kept apart from the pipeline
    /// so the absolute override has something to restore.
    private var configuredPointer = PointerInputConfiguration()
    private let sendKeyboardEvent: (Int16, CChar, CChar) -> Void
    private let sendMouseButtonEvent: (CChar, Int32) -> Void
    private let currentModifierFlags: () -> NSEvent.ModifierFlags
    private let cursor: any CursorCapturing
    private let systemShortcuts: any SystemShortcutCapturing
    private let expose: any ExposeWatching
    /// Test seam for the display lookup, which needs a live WindowServer.
    private let cursorTargetOverride: (() -> CursorCaptureTarget?)?
    /// Test seam for the AppKit key-window state.
    private let streamWindowIsKeyOverride: (() -> Bool)?
    /// Test seam for AppKit's cross-process point hit test. Nil in the app.
    var cursorOcclusionProbeOverride: ((CGPoint) -> Bool)?
    /// Test seam for the live pointer location. Nil in the app.
    var macPointerLocationOverride: (() -> CGPoint)?
    /// Test seam for the live mouse-button state. Nil in the app.
    var pressedMouseButtonsOverride: (() -> Int)?
    /// Test seam for the app's activation state. Nil in the app.
    var appIsActiveOverride: (() -> Bool)?
    /// Test seam for the monotonic clock. Nil in the app.
    var uptimeOverride: (() -> TimeInterval)?
    /// The band at the top of the video that the window's own title bar
    /// occupies, in AppKit screen coordinates, or nil when there is no title
    /// bar over the video. See ``pointerIsInTitleBarBand()``.
    public var cursorCaptureTitleBarBandProvider: (() -> CGRect?)?
    /// Whether the pointer was given back because Exposé came up, which is the
    /// one release this controller undoes on its own: the user asked for
    /// Mission Control, not for the stream to stop taking their mouse.
    private var releasedForExpose = false
    /// True while the WindowManager shield is onscreen. AppKit emits key and
    /// activation notifications during that animation, so this is separate
    /// from whether capture happened to be active when the shield appeared.
    private var missionControlIsShowing = false
    /// Geometric hover state survives capture changes. This is what lets
    /// Command-U release the pointer for window controls without an immediate
    /// mouse-move recapturing it.
    private var pointerIsInsideStream = false
    private var hoverCaptureConsumed = false
    /// Hover capture can own pointer events without changing AppKit's key
    /// window. It never claims a key event from the foreground window.
    private var capturesPointerWithoutKeyWindow = false
    /// When this controller last saw a pointer event during a hover capture.
    /// The watch skips its window-server probe while they are still arriving:
    /// AppKit routing one here is already the answer the probe would give.
    private var lastBackgroundPointerEvent: TimeInterval?
    /// Event time of the last loose-pointer motion. Unlike the watch's arrival
    /// time above, this distinguishes a real routing gap from a queued batch
    /// that the main thread happened to receive late.
    private var lastLoosePointerMotionTimestamp: TimeInterval?
    private var backgroundPointerWatch: Task<Void, Never>?
    /// Eight times a second, and only while the events have stopped. Fast
    /// enough that the pointer is handed back before it can be brought back
    /// over the video, and idle by construction while it is being used.
    private static let backgroundPointerWatchMilliseconds = 120
    private static let backgroundPointerWatchInterval: TimeInterval = 0.12
    /// The local and remote placement held until the host acknowledges the
    /// ownership generation. A visible unrestricted desktop uses it to seed
    /// normalized motion; a restricted/game state enters relative capture
    /// without sending an absolute packet.
    private struct PendingCursorCapture {
        var target: CursorCaptureTarget?
        var point: CGPoint
        var refreshesFromLocalCursor: Bool
        /// True when a blocked host edge is being reacquired while the local
        /// pointer remains captured. Ordinary entry waits to engage until the
        /// same acknowledgement arrives.
        var keepsCaptureActive: Bool
        /// The refused edge came from normalized motion, so Moonlight's virtual
        /// cursor already holds `point` and needs no second host position send.
        var reusesNormalizedVirtualCursor = false
        /// AppKit motion received while this blocked-edge acquire is in flight.
        /// Sending it through ordinary relative input would race the resumed
        /// normalized cursor and produce the one-frame edge flash.
        var deferredDeltaX = 0.0
        var deferredDeltaY = 0.0
        /// The same motion in device counts, for a replay that ends up on the
        /// ordinary relative path.
        var deferredCountsX = 0.0
        var deferredCountsY = 0.0
    }
    private var pendingCursorCapture: PendingCursorCapture?
    /// The ordinary-relative delta source, built on the first capture and kept
    /// afterwards. Absolute and normalized cursor-sync motion still use AppKit.
    private var gameControllerMouse: GCMouseSource?
    private var gameControllerMouseObservers: [any NSObjectProtocol] = []
    /// Which source owes the host each sample of game motion while
    /// GameController lists a mouse. See
    /// ``submitGameMotion(deltaX:deltaY:eventTime:)``.
    private var gameControllerSilence = GameControllerSilence()
    /// Whether the published policy has GameController sending ordinary
    /// motion. Its edges are the handovers ``GameControllerSilence`` is told
    /// about.
    private var gameControllerSendsMotion = false
    /// Test seam for GameController's deliveries. When set, GameController
    /// counts as listing a mouse & this is what it has delivered. Nil in the
    /// app.
    var gameControllerActivityOverride: (() -> GCMouseActivity)?
    /// The law motion last went out under in this capture, or nil before the
    /// first sample path is published. See ``MotionLaw``.
    private var installedMotionLaw: MotionLaw?
    /// The handover about to be published, for the line that logs it.
    private var pendingSourceFlip: GameControllerSilence.Flip?
    /// How long the switch about to be published waited for a movement or a
    /// drag to end, for the same line.
    private var motionSwitchHeldFor: TimeInterval?
    /// Test seam: every `INP-032` line, as it's logged. Nil in the app.
    var onMotionSwitchLogged: ((String) -> Void)?
    /// `NSEvent.timestamp` of the last relative sample that moved. A transport
    /// change toward the desktop waits for a gap after it.
    private var lastRelativeMotionEventTime: TimeInterval = 0
    /// The process-wide coalescing setting as capture found it, & what this
    /// capture last set it to.
    private var mouseCoalescingBeforeCapture: Bool?
    private var mouseCoalescingApplied: Bool?
    private let mouseCoalescing: any MouseCoalescingSwitching
    /// The streamed viewport as the motion path last resolved it. See
    /// ``resolvedMotionViewport()``.
    private var motionViewport: (rect: CGRect?, at: TimeInterval)?
    /// What each path cost, on the path itself. Named apart in the signpost
    /// stream so an Instruments trace shows which source produced an interval
    /// without having to read a counter to find out.
    private let appKitTiming = MotionSourceTiming(signpostName: "motion-appkit")
    private let gameControllerTiming = MotionSourceTiming(signpostName: "motion-gc")
    /// Edges the handoff gate has already refused for the host position now in
    /// force, subtracted from what ``pinnedHostEdges`` publishes & cleared
    /// when that position, the ownership generation or the window's geometry
    /// changes.
    ///
    /// Without it a refused edge costs a crossing record and a main-actor drain
    /// on every delta for as long as the pointer pushes at it, and the fast
    /// path holds the outward motion back in between. With it the refusal is
    /// paid once per host position & the deltas after it are ordinary motion
    /// again. The gate's answer cannot change before then: it is a function of
    /// the edge & the seam point, & the seam point comes from the host
    /// position & the window.
    ///
    /// ``releaseAtTrackedRelativeEdge(deltaX:deltaY:)`` deliberately does not
    /// consult this. It runs the gate itself on every sample.
    private var refusedHandoffEdges: PointerMotionRouter.HostEdges = []
    /// The host position & ownership generation those refusals were given for.
    private var refusedHandoffPosition: CGPoint?
    private var refusedHandoffGeneration: UInt32 = 0
    /// True for the length of one ``release(cursorAt:keepingCursorInPlace:)``.
    /// Only the published policy reads it: the main actor cannot observe its
    /// own release halfway through, but a delta arriving on another thread can.
    private var isReleasingPointer = false
    /// The absolute cursor displacement caused by parking an outside Mac
    /// cursor inside the stream. WindowServer folds this into the next
    /// relative NSEvent, so that event subtracts the displacement once.
    private var relativeMotionRebase: RelativeMotionRebase?
    /// When the debt above was armed, so it can stop being claimable. Read only
    /// while ``relativeMotionRebase`` is non-nil.
    private var relativeMotionRebaseArmedAt: TimeInterval = 0
    /// The transport that stays installed while a held mouse button or a
    /// movement under way defers a motion-path change, or nil when nothing is
    /// deferred. See
    /// ``reconcileCursorSyncMotionChange(previouslyUsedNormalizedMotion:)``.
    private var deferredMotionPathTransport: Bool?
    /// When that deferral began, for the log line of the switch it delays.
    private var deferredMotionPathSince: TimeInterval?
    /// The bound on that wait. See ``startCursorAcquireTimeout()``.
    private var cursorAcquireTimeout: Task<Void, Never>?
    private let hooks = InputHooks()
}

// MARK: - Cursor

/// An AppKit-global cursor point. It stays in the same coordinate space as the
/// edge-release point until `CursorCapture` performs their shared Quartz warp.
struct CursorCaptureTarget: Sendable, Equatable {
    var appKitScreenPoint: CGPoint
}

/// A cursor warp expressed in the same top-left global coordinate space and
/// direction as `NSEvent.deltaX` and `deltaY`.
struct RelativeMotionRebase: Sendable, Equatable {
    var deltaX: Double
    var deltaY: Double

    /// Whether one relative sample plausibly carries this warp.
    ///
    /// WindowServer folds a `CGWarpMouseCursorPosition` displacement into the
    /// next physical event, bundled with whatever real movement that event also
    /// carried — but it does not always do it, and subtracting the debt from an
    /// event that never contained it turns a one-count jitter sample into a
    /// warp-sized jump the other way. The session tapes caught exactly that:
    /// `raw=(-1,0) debt=(-464,-16) forwarded=(+463,+16)`.
    ///
    /// The question is geometric rather than per-axis, because the warp is one
    /// displacement: project the sample onto it and ask whether the sample
    /// travelled at least as far along that direction. The slack absorbs real
    /// movement made *against* the warp inside the same event, which for a
    /// single sample of one hand is a few tens of points at most.
    func isCarried(byDeltaX deltaX: Double, deltaY: Double) -> Bool {
        let length = (self.deltaX * self.deltaX + self.deltaY * self.deltaY).squareRoot()
        guard length.isFinite, length > 0 else { return true }
        let along = (deltaX * self.deltaX + deltaY * self.deltaY) / length
        return along + Self.slack(forDebtOfLength: length) >= length
    }

    /// How far short of the debt a sample may fall & still be carrying it.
    ///
    /// ``carriedSlack`` for a parking warp of ordinary size, & never more
    /// than ``carriedSlackFraction`` of the debt. A flat 32 points is more
    /// than a short debt's whole length, so any sample would claim it: a
    /// 20-point debt would come off a 1-point nudge that never contained the
    /// warp, & the cursor would jump 19 points the other way. Capped, a
    /// sample has to travel at least half a debt's length along it.
    static func slack(forDebtOfLength length: Double) -> Double {
        min(carriedSlack, length * carriedSlackFraction)
    }

    /// Points. Comfortably larger than one sample of real hand movement, and
    /// far smaller than a parking warp: the smallest bogus claim in the tapes
    /// was a 1-point sample against an 80-point debt, and the largest genuine
    /// shortfall was 2 points against a 29-point debt.
    static let carriedSlack = 32.0

    /// The share of a debt the slack may reach. Half keeps the 2-point
    /// shortfall against a 29-point debt claimed, with 14.5 points of slack,
    /// & stops a sample shorter than half a debt from claiming it.
    static let carriedSlackFraction = 0.5

    /// Seconds a debt keeps waiting once a sample has arrived that is not
    /// carrying it.
    ///
    /// macOS 26 can hold a subset of mouse events in a roughly 100 ms bucket,
    /// so the carrying event may not be the first one to arrive. Past that
    /// bucket, a debt no sample has claimed is only waiting to be subtracted
    /// from an unrelated movement.
    ///
    /// It is not a deadline on the warp. WindowServer folds the discontinuity
    /// into the next physical event however long the hand rests first, so this
    /// is measured against samples that arrived and did not carry it rather
    /// than against the arming: a debt sitting through a pause with nothing to
    /// compare itself to stays armed.
    static let claimableSeconds = 0.1
}

/// Whether physical mouse movement also advances the hidden local cursor.
/// This is independent of the packet format sent to the host.
enum CursorCaptureAssociation: Sendable, Equatable {
    case associated
    case disassociated
}

enum CursorCoordinateSpace {
    static func appKitPoint(fromNormalizedTopLeft point: CGPoint,
                            in viewport: CGRect) -> CGPoint {
        let x = min(max(point.x, 0), 1)
        let y = min(max(point.y, 0), 1)
        return CGPoint(x: viewport.minX + viewport.width * x,
                       y: viewport.maxY - viewport.height * y)
    }

    /// Converts AppKit's global bottom-left coordinates to Quartz's global
    /// top-left coordinates. Displays above or below the main display follow
    /// from the same reflection around the main display's height.
    static func quartzGlobalPoint(fromAppKit point: CGPoint,
                                  mainDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: mainDisplayHeight - point.y)
    }

}

/// The local cursor position and optional relative lock, owned separately from the
/// controller so the lock can be restored from a `deinit` that has no main
/// actor to hop to.
///
/// The CoreGraphics calls are safe from any thread. Hiding and showing are
/// counted by the window server, so beginning capture twice and releasing once
/// would leave the cursor hidden. The lock makes the pair idempotent.
protocol CursorCapturing: Sendable {
    @discardableResult
    func beginCapture(association: CursorCaptureAssociation,
                      at target: CursorCaptureTarget?,
                      tracksRelativeMotion: Bool) -> RelativeMotionRebase?
    func release(atAppKitScreenPoint point: CGPoint?)
}

extension CursorCapturing {
    func release() {
        release(atAppKitScreenPoint: nil)
    }
}

private final class CursorCapture: CursorCapturing {
    private struct State: Sendable {
        var hidden = false
        var disassociated = false
    }

    private let state = Mutex(State())

    func beginCapture(association: CursorCaptureAssociation,
                      at target: CursorCaptureTarget?,
                      tracksRelativeMotion: Bool) -> RelativeMotionRebase? {
        state.withLock { state in
            // Hide first so a keyboard recapture does not flash the warp.
            if !state.hidden {
                CGDisplayHideCursor(CGMainDisplayID())
                state.hidden = true
            }

            switch association {
            case .disassociated:
                // Break the hardware-to-cursor association before parking the
                // hidden cursor. WindowServer still folds the warp into the
                // next physical relative event, so return that discontinuity
                // for the controller to subtract once.
                if !state.disassociated {
                    CGAssociateMouseAndMouseCursorPosition(0)
                    state.disassociated = true
                }
            case .associated:
                if state.disassociated {
                    CGAssociateMouseAndMouseCursorPosition(1)
                    state.disassociated = false
                }
            }

            guard let target else { return nil }
            if tracksRelativeMotion {
                return warpForRelativeCapture(
                    toAppKitScreenPoint: target.appKitScreenPoint)
            }
            warp(toAppKitScreenPoint: target.appKitScreenPoint)
            return nil
        }
    }

    func release(atAppKitScreenPoint point: CGPoint?) {
        state.withLock { state in
            guard state.hidden || state.disassociated || point != nil else { return }
            // Place while hidden, then reassociate, then reveal. The warp
            // comes first so the reveal can never flash a stale position, and
            // the association call lands after it because a warp starts the
            // window server's local-event suppression interval, which would
            // otherwise swallow the first stretch of real motion right at the
            // handoff seam; reasserting the association resets it.
            if let point {
                warp(toAppKitScreenPoint: point)
            }
            if state.disassociated || point != nil {
                CGAssociateMouseAndMouseCursorPosition(1)
                state.disassociated = false
            }
            if state.hidden {
                CGDisplayShowCursor(CGMainDisplayID())
                state.hidden = false
            }
        }
    }

    /// Both sides of a Cursor Sync handoff use this exact conversion and API.
    /// Keeping the AppKit point global preserves negative and vertically offset
    /// display origins without introducing a second display-local Y transform.
    private func warp(toAppKitScreenPoint point: CGPoint) {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        _ = CGWarpMouseCursorPosition(
            CursorCoordinateSpace.quartzGlobalPoint(
                fromAppKit: point,
                mainDisplayHeight: mainHeight))
    }

    /// Parks the hidden cursor for safe macOS hit-testing and returns the
    /// discontinuity that WindowServer will add to the next relative event.
    /// Sampling and warping in Quartz-global coordinates keeps vertically
    /// offset displays and the NSEvent Y direction unambiguous.
    private func warpForRelativeCapture(
        toAppKitScreenPoint point: CGPoint
    ) -> RelativeMotionRebase? {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let target = CursorCoordinateSpace.quartzGlobalPoint(
            fromAppKit: point,
            mainDisplayHeight: mainHeight)
        let current = CGEvent(source: nil)?.location
            ?? CursorCoordinateSpace.quartzGlobalPoint(
                fromAppKit: NSEvent.mouseLocation,
                mainDisplayHeight: mainHeight)
        guard CGWarpMouseCursorPosition(target) == .success else { return nil }
        let deltaX = Double(target.x - current.x)
        let deltaY = Double(target.y - current.y)
        guard deltaX != 0 || deltaY != 0 else { return nil }
        return RelativeMotionRebase(deltaX: deltaX, deltaY: deltaY)
    }

}

private struct NoopCursorCapture: CursorCapturing {
    func beginCapture(association: CursorCaptureAssociation,
                      at target: CursorCaptureTarget?,
                      tracksRelativeMotion: Bool) -> RelativeMotionRebase? { nil }
    func release(atAppKitScreenPoint point: CGPoint?) {}
}

// MARK: - Mouse coalescing

/// AppKit's process-wide switch for merging queued mouse motion, behind a
/// seam: a test that flipped the real one would change what every other test
/// in the process observes.
@MainActor
protocol MouseCoalescingSwitching: AnyObject {
    var isEnabled: Bool { get set }
}

private final class SystemMouseCoalescing: MouseCoalescingSwitching {
    var isEnabled: Bool {
        get { NSEvent.isMouseCoalescingEnabled }
        set { NSEvent.isMouseCoalescingEnabled = newValue }
    }
}

/// Remembers what it was set to & touches nothing. Starts on, as AppKit does.
final class DetachedMouseCoalescing: MouseCoalescingSwitching {
    var isEnabled = true
    init() {}
}

// MARK: - System keyboard shortcuts

/// The window server's global hotkey mode, owned separately so `deinit` can
/// restore it even though the input controller is main-actor isolated.
protocol SystemShortcutCapturing: Sendable {
    func engage()
    func release()
}

/// Uses the same CoreGraphics Services switch SDL's macOS keyboard grab uses.
/// The symbols are resolved at runtime: they are present on supported macOS
/// releases but are not in the public SDK headers, and a missing symbol must
/// leave ordinary capture working rather than fail launch.
private final class SystemShortcutCapture: @unchecked Sendable, SystemShortcutCapturing {
    private typealias ConnectionID = UInt32
    private typealias MainConnection = @convention(c) () -> ConnectionID
    private typealias GetMode = @convention(c) (ConnectionID, UnsafeMutablePointer<Int32>) -> CGError
    private typealias SetMode = @convention(c) (ConnectionID, Int32) -> CGError

    private static let disabled: Int32 = 1

    private let lock = NSLock()
    private var priorMode: Int32?
    private let mainConnection: MainConnection?
    private let getMode: GetMode?
    private let setMode: SetMode?

    init() {
        let path = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else {
            mainConnection = nil
            getMode = nil
            setMode = nil
            return
        }
        mainConnection = Self.symbol("CGSMainConnectionID", in: handle, as: MainConnection.self)
        getMode = Self.symbol("CGSGetGlobalHotKeyOperatingMode", in: handle, as: GetMode.self)
        setMode = Self.symbol("CGSSetGlobalHotKeyOperatingMode", in: handle, as: SetMode.self)
    }

    func engage() {
        lock.lock()
        defer { lock.unlock() }
        guard priorMode == nil, let mainConnection, let getMode, let setMode else { return }
        let connection = mainConnection()
        var current: Int32 = 0
        guard getMode(connection, &current) == .success,
              setMode(connection, Self.disabled) == .success else {
            ServalLog.failure(.inputHotkeyDisableFailed, "could not disable macOS global hotkeys for keyboard capture")
            return
        }
        priorMode = current
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard let priorMode, let mainConnection, let setMode else { return }
        self.priorMode = nil
        if setMode(mainConnection(), priorMode) != .success {
            ServalLog.failure(.inputHotkeyRestoreFailed, "could not restore macOS global hotkeys after keyboard capture")
        }
    }

    private static func symbol<T>(_ name: String, in handle: UnsafeMutableRawPointer,
                                  as type: T.Type) -> T? {
        guard let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: type)
    }
}

private struct NoopSystemShortcutCapture: SystemShortcutCapturing {
    func engage() {}
    func release() {}
}

// MARK: - AppKit registrations

/// The event monitor and the activation observer, held apart from the
/// controller for the same reason ``CursorCapture`` is: `deinit` cannot reach
/// main-actor state, but it can reach this.
private final class InputHooks: @unchecked Sendable {
    // The tokens are opaque AppKit objects and not `Sendable`. They are
    // created and removed on the main thread only: `install` and `remove` are
    // called from the controller's main-actor methods, and the one other
    // caller, `removeFromMainThread`, runs from a `deinit`, which by
    // definition happens when no other reference to this object exists and
    // which bounces the work to the main queue. There is no concurrent access
    // for a lock to protect; the conformance exists so `deinit` can capture
    // this object in that bounce.
    private var monitor: Any?
    private var observer: (any NSObjectProtocol)?
    private var activationObserver: (any NSObjectProtocol)?
    private var resignKeyObserver: (any NSObjectProtocol)?
    private var becomeKeyObserver: (any NSObjectProtocol)?
    private var geometryObservers: [any NSObjectProtocol] = []

    func install(monitorHandler: @escaping (NSEvent) -> NSEvent?,
                 deactivationHandler: @escaping @Sendable @MainActor () -> Void,
                 activationHandler: @escaping @Sendable @MainActor () -> Void) {
        remove()
        monitor = NSEvent.addLocalMonitorForEvents(matching: Self.mask, handler: monitorHandler)
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            // `queue: .main` is what makes this safe: the block is delivered
            // on the main thread, which is the main actor.
            MainActor.assumeIsolated { deactivationHandler() }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { activationHandler() }
        }
    }

    /// Watches one window stop being key.
    ///
    /// Application-level activation notifications do not fire when the user
    /// moves between two windows of the same app, so without this the pointer
    /// stayed captured while Settings was in front and ate everything typed
    /// into it.
    func observeWindow(_ window: NSWindow,
                       resignKey: @escaping @Sendable @MainActor () -> Void,
                       becomeKey: @escaping @Sendable @MainActor () -> Void,
                       geometryChanged: @escaping @Sendable @MainActor () -> Void) {
        removeWindowObservers()
        // Everything that changes where the window's content sits on screen.
        // The motion path caches the viewport & drops it on any of these.
        geometryObservers = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.didChangeBackingPropertiesNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ].map { name in
            NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main
            ) { _ in MainActor.assumeIsolated { geometryChanged() } }
        }
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { _ in MainActor.assumeIsolated { resignKey() } }
        // The counterpart, so coming back from Settings to the stream is a way
        // in as well as Command-Tab. Moving between two windows of one app
        // never touches the application-level notifications.
        becomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { _ in MainActor.assumeIsolated { becomeKey() } }
    }

    func removeWindowObservers() {
        for observer in geometryObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        geometryObservers.removeAll(keepingCapacity: true)
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
        }
        resignKeyObserver = nil
        if let becomeKeyObserver {
            NotificationCenter.default.removeObserver(becomeKeyObserver)
        }
        becomeKeyObserver = nil
    }

    func remove() {
        removeWindowObservers()
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    /// ``remove()``, on the main thread, whatever thread this is called from.
    func removeFromMainThread() {
        if Thread.isMainThread {
            remove()
        } else {
            DispatchQueue.main.async { self.remove() }
        }
    }

    private static let mask: NSEvent.EventTypeMask = [
        .keyDown, .keyUp, .flagsChanged,
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .leftMouseUp,
        .rightMouseDown, .rightMouseUp,
        .otherMouseDown, .otherMouseUp,
        .scrollWheel, .magnify
    ]
}

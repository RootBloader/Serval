import AppKit
import MoonlightCore
import QuartzCore

/// Fullscreen for latency-sensitive streams.
///
/// Native AppKit fullscreen reserves the display safe area on MacBook panels with
/// a camera housing. This mode keeps the same AppKit-owned window, replaces its
/// ordinary frame with a genuinely borderless one, fills the physical screen,
/// and restores the exact previous window state on exit.
@MainActor
enum StreamFullscreenMode {
    private struct SavedState {
        var frame: NSRect
        var styleMask: NSWindow.StyleMask
        var collectionBehavior: NSWindow.CollectionBehavior
        var level: NSWindow.Level
        var title: String
        var titleVisibility: NSWindow.TitleVisibility
        var titlebarAppearsTransparent: Bool
        var isMovable: Bool
        var hasShadow: Bool
        var contentAspectRatio: NSSize
        var contentMinSize: NSSize
        var resizeIncrements: NSSize
        var additionalSafeAreaInsets: NSEdgeInsets
        var titlebarContainerWasHidden: Bool?
        var toolbarWasVisible: Bool?
        /// The toolbar itself, not just whether it was showing.
        ///
        /// Going borderless does not hide a window's toolbar, it takes it away:
        /// `window.toolbar` reads back nil for the whole fullscreen state and
        /// stays nil when the style mask is restored, so putting `isVisible`
        /// back on the way out sets a property on nothing. SwiftUI owns this
        /// object and does not always attach a replacement, which is what left
        /// a returning window with no End Stream item and, because a unified
        /// toolbar is what draws the window title, no title either.
        var toolbar: NSToolbar?
        var presentationOptions: NSApplication.PresentationOptions
        var coversSystemSurfaces: Bool
        /// The display this stream went fullscreen on, by ID.
        ///
        /// Never rewritten, so a monitor that is unplugged and plugged back in
        /// takes the picture back. An ID is the only durable way to name a
        /// display across a reconfiguration: attaching or removing one moves the
        /// origin of the global coordinate space, so the frame a display had a
        /// moment ago can belong to a different display now.
        var enteredDisplayID: CGDirectDisplayID
        /// Where the window was last put in the window order. Ordering is a
        /// window-server call, so it is made when the answer changes rather than
        /// on every event that re-asserts the rest of the state.
        var ordering: Ordering
        var cursorEdgeAlignmentGate: CursorEdgeAlignmentGate
        var automaticTerminationActivity: any NSObjectProtocol
    }

    /// Where a fullscreen stream sits in the window order.
    private enum Ordering {
        /// Serval is the front app. The picture is in front, below an open
        /// Settings window.
        case front
        /// Anything else is the front app. The picture stays on screen at the
        /// ordinary level, behind whatever that app brought forward, whatever
        /// this Mac's display count is.
        case behind
    }

    /// Hides both system surfaces on a single-display Mac.
    /// `SavedState.presentationOptions` restores their exact prior behavior when
    /// the same window returns to windowed mode.
    ///
    /// Presentation options belong to the application, not to a screen, and
    /// macOS has no per-display equivalent: `.hideMenuBar` takes the menu bar
    /// off every display, including the ones the stream never covers. With more
    /// than one display Serval uses the other way of removing a system surface
    /// and sits above it instead. See ``systemSurfaceLevel``.
    private static let presentationOptions: NSApplication.PresentationOptions =
        [.hideDock, .hideMenuBar]

    /// Set for an instant by ``requestDockHideAgain()``. Both surfaces stay
    /// hidden under it unless the pointer is at their edge of the display.
    private static let interimPresentationOptions: NSApplication.PresentationOptions =
        [.autoHideDock, .autoHideMenuBar]

    /// Runs while presentation options are what hides the Dock: a fullscreen
    /// stream, Serval in front, one display.
    private static let dockHideWatch = DockHideWatch()

    /// One level above the menu bar (24) and the Dock (20), so a borderless
    /// window covering a display hides both on that display and leaves every
    /// other display's menu bar drawn and clickable.
    private static let systemSurfaceLevel = NSWindow.Level(
        rawValue: NSWindow.Level.mainMenu.rawValue + 1)

    /// Where a second Serval window has to sit while a stream covers the menu
    /// bar. Settings is reachable during a stream, and at the ordinary level it
    /// would open behind the picture with nothing on screen to say so.
    static var companionWindowLevel: NSWindow.Level {
        savedStates.values.contains(where: \.coversSystemSurfaces)
            ? NSWindow.Level(rawValue: systemSurfaceLevel.rawValue + 1)
            : .normal
    }

    /// Advanced Profiling: log each front/behind ordering change (`WIN-001`).
    static var logsOrderingChanges = false

    /// How a stream that opens fullscreen arrives: the display starts to dim,
    /// and the window grows from where it is until it fills the display.
    /// Toggling fullscreen during a stream stays instant.
    struct Entrance {
        /// Where Exit Full Screen puts the window afterwards: the frame it
        /// would have had windowed, in the stream's shape, not the
        /// browser-sized one it grows from.
        var restoringFrame: NSRect
        /// Called once the window has stopped moving. True when it filled the
        /// display, false when fullscreen was left before it got there.
        var completion: @MainActor (Bool) -> Void
    }

    private struct EntranceState {
        var driver: EntranceDriver
        var dim: NSWindow
        var completion: @MainActor (Bool) -> Void
        var resignObserver: any NSObjectProtocol
    }

    /// Timed from the display's refresh, so the curves are the same on a 60 Hz
    /// and a 120 Hz panel. The dim builds over 0.8 s on an ease-in-out rather
    /// than landing at once. The title bar fades over the first 0.25 s, the
    /// window starts growing then, and it fills the display 0.7 s later, with
    /// the dim finishing around it.
    private static let entranceDimDuration: CFTimeInterval = 0.8
    private static let entranceFillDelay: CFTimeInterval = 0.25
    private static let entranceFillDuration: CFTimeInterval = 0.7
    private static let entranceDimAlpha: CGFloat = 0.5
    /// A slow start and a long, soft landing.
    private static let entranceFillCurve = CubicBezierEasing(0.45, 0, 0.12, 1)

    private static var savedStates: [ObjectIdentifier: SavedState] = [:]
    private static var fullscreenObservers: [ObjectIdentifier: [any NSObjectProtocol]] = [:]
    private static var entrances: [ObjectIdentifier: EntranceState] = [:]

    /// True from the start of an entrance, so nothing else resizes or reshapes
    /// the window while it grows.
    static func isActive(_ window: NSWindow) -> Bool {
        savedStates[ObjectIdentifier(window)] != nil
    }

    /// True while an entrance is moving the window. The window is not
    /// fullscreen yet for SwiftUI's purposes: it still has its title bar and
    /// toolbar, faded out, and `isFullscreen` flips when the display is filled.
    static func isEntering(_ window: NSWindow) -> Bool {
        entrances[ObjectIdentifier(window)] != nil
    }

    /// Windowed streams may hand the cursor back through any content edge.
    /// Fullscreen streams may do so only through the exact span where another
    /// display touches that edge in macOS's global display arrangement.
    static func cursorCanLeave(_ window: NSWindow,
                               through edge: CursorSyncEdge,
                               at point: CGPoint) -> Bool {
        guard let state = savedStates[ObjectIdentifier(window)] else {
            return true
        }
        return state.cursorEdgeAlignmentGate.allows(
            edge, atAppKitScreenPoint: point)
    }

    /// The exact openings enforced by ``cursorCanLeave(_:through:at:)``, in a
    /// form the fullscreen surface can draw. Returning the saved gate rather
    /// than reconstructing the display arrangement keeps the light and the
    /// handoff on one source of truth.
    static func cursorHandoffPassages(
        _ window: NSWindow
    ) -> [CursorEdgeAlignmentGate.NormalizedPassage] {
        savedStates[ObjectIdentifier(window)]?
            .cursorEdgeAlignmentGate.normalizedPassages ?? []
    }

    @discardableResult
    static func enter(
        _ window: NSWindow,
        targetScreen: NSScreen?,
        entrance: Entrance? = nil,
        updatePresentationState: @escaping @MainActor () -> Void = {}
    ) -> Bool {
        let id = ObjectIdentifier(window)
        guard savedStates[id] == nil else {
            updatePresentationState()
            return true
        }
        guard !window.styleMask.contains(.fullScreen) else { return false }
        guard let window = window as? StreamPresentationWindow else {
            ServalLog.event(.fullscreenState,
                            "custom fullscreen rejected a non-Serval main window")
            return false
        }
        let screens = NSScreen.screens
        let requestedScreen = targetScreen ?? window.screen ?? NSScreen.main
        guard let screen = liveScreen(matching: requestedScreen, in: screens)
                ?? screens.first else { return false }

        // Taken when deactivation ordered this app's only window out, which
        // made AppKit ask an inactive app with no visible windows to quit.
        // Deactivation leaves the window on screen now, but Command-H still
        // takes it off while this mode owns it, and the hold costs nothing.
        let automaticTerminationActivity = ProcessInfo.processInfo.beginActivity(
            options: .automaticTerminationDisabled,
            reason: "Custom fullscreen may temporarily hide Serval's window")

        savedStates[id] = SavedState(
            frame: entrance?.restoringFrame ?? window.frame,
            styleMask: window.styleMask,
            collectionBehavior: window.collectionBehavior,
            level: window.level,
            title: window.title,
            titleVisibility: window.titleVisibility,
            titlebarAppearsTransparent: window.titlebarAppearsTransparent,
            isMovable: window.isMovable,
            hasShadow: window.hasShadow,
            contentAspectRatio: window.contentAspectRatio,
            contentMinSize: window.contentMinSize,
            resizeIncrements: window.resizeIncrements,
            additionalSafeAreaInsets: window.contentView?.additionalSafeAreaInsets
                ?? NSEdgeInsetsZero,
            titlebarContainerWasHidden: titlebarContainer(in: window)?.isHidden,
            toolbarWasVisible: window.toolbar?.isVisible,
            toolbar: window.toolbar,
            presentationOptions: NSApp.presentationOptions,
            coversSystemSurfaces: false,
            enteredDisplayID: screen.displayID,
            // Entry orders the window front itself, below. Recording that here
            // keeps the first `apply` from making the same call twice inside a
            // transition measured in single-digit milliseconds.
            ordering: .front,
            // `NSScreen.screens` is deliberately read on every fullscreen
            // entry. Nothing from the previous toggle is reused.
            cursorEdgeAlignmentGate: CursorEdgeAlignmentGate(
                sourceFrame: screen.frame,
                displayFrames: screens.map(\.frame)),
            automaticTerminationActivity: automaticTerminationActivity)

        SettingsWindowRegistry.close()

        window.enforcesLiveResizeMinimum = false
        window.allowsUnconstrainedFullscreenFrame = true

        // Not while another app is in front. The entrance raises a dim and the
        // growing window above the menu bar for the best part of a second, and
        // `didResignActiveNotification` can't end it early because the app
        // resigned before it started. That is a dim and a growing window over
        // whatever the user is working in. `takeDisplay` takes the display in
        // one run and `apply` drops the window behind the front app in the same
        // pass.
        if let entrance, window.isVisible, NSApp.isActive {
            beginEntrance(window, screen: screen, entrance: entrance,
                          updatePresentationState: updatePresentationState)
        } else {
            takeDisplay(window, screen: screen,
                        updatePresentationState: updatePresentationState)
            entrance?.completion(true)
        }
        return true
    }

    /// The window takes the display in one synchronous run: borderless, over
    /// the menu bar and the Dock, at the display's frame. An entrance runs this
    /// once the window has grown to that frame, with `uncover` taking its dim
    /// away after the window is borderless and before `apply` can lower it.
    private static func takeDisplay(
        _ window: StreamPresentationWindow,
        screen: NSScreen,
        updatePresentationState: @MainActor () -> Void,
        entranceMilliseconds: Int? = nil,
        uncover: () -> Void = {}
    ) {
        // The window stays on screen for all of this.
        //
        // It used to be ordered out first, to keep the frame view's rebuild out
        // of the compositor, and ordered back at the end. Measured, that left
        // it off screen for 16 ms in the steady state and 33 ms on the first
        // entry, which is one to two composites of bare desktop, with the menu
        // bar and the Dock going away inside the gap. That is the whole of what
        // made this transition read as three separate events. Everything below
        // is one synchronous run of about 7 ms, comfortably inside a 60 Hz
        // frame, so the compositor has no intermediate state to show and no
        // gap to fill with the desktop.
        window.toolbar?.isVisible = false
        window.contentAspectRatio = .zero
        window.resizeIncrements = NSSize(width: 1, height: 1)
        window.contentMinSize = .zero
        // This is an AppKit-owned StreamPresentationWindow, whose subclass is
        // explicitly keyable. It does not need the titled-frame workaround a
        // SwiftUI scene window needed, and borderless removes both the toolbar
        // container and AppKit's rounded window mask.
        window.styleMask = .borderless
        // The title stays visible, on a window that has nowhere to draw it.
        //
        // Hiding it here is what cost a returning window its title. Borderless
        // has no title bar, so `.hidden` changes nothing on screen while this
        // mode owns the window, but AppKit keeps the value and puts it back
        // when the title bar is rebuilt on the way out, after `exit` has
        // already restored the saved one. Measured: a window that went in with
        // this line came back reading `.hidden` and drew its traffic lights and
        // its toolbar item but no title. Without it, the title comes back.
        window.titlebarAppearsTransparent = true
        // Still fullscreen-capable while this mode owns the window, so the
        // system's fullscreen command stays live and can be used to leave.
        // Nothing native can result: the window turns that command into this
        // mode's own exit.
        window.collectionBehavior = [.fullScreenPrimary]
        window.isMovable = false
        window.hasShadow = false
        window.contentView?.additionalSafeAreaInsets = NSEdgeInsetsZero

        // One event: the window takes the display, and the menu bar and the Dock
        // go with it because the picture is over them, not because a separate
        // call hid them a frame earlier.
        //
        // Raising the level first is what makes that simultaneity structural
        // instead of a matter of two calls landing in the same composite. It is
        // also the only mechanism that is per-display: presentation options are
        // an application-wide switch that takes the menu bar off every screen,
        // while a window covers exactly the one it is on.
        window.level = systemSurfaceLevel
        window.setFrame(screen.frame, display: true)
        // The corners are square and the window is opaque over the whole
        // display only once this commits, so the dim goes after it.
        if entranceMilliseconds != nil {
            window.displayIfNeeded()
            CATransaction.flush()
        }
        uncover()
        // With both surfaces already covered, settle on whichever mechanism
        // this display count wants for the rest of the stream. On one display
        // that trades the cover for presentation options, which keeps Mission
        // Control and ordinary window ordering intact; the trade cannot be seen
        // because the screen looks identical on either side of it, and `apply`
        // hides the menu bar before it drops the level, so no frame exists in
        // which the bar could draw back over the picture.
        apply(to: window, isActive: true)
        // SwiftUI's safe-area and toolbar state must settle in this same run.
        // Updating it later exposes a second video-layer layout one frame after
        // the AppKit geometry has changed.
        updatePresentationState()
        window.contentView?.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        window.makeKeyAndOrderFront(nil)
        window.toolbar?.isVisible = false
        observeFullscreenState(window)
        // A stream can reach its first frame after the user has switched to
        // something else, and everything above takes the display as if Serval
        // were in front. Nothing to do in the ordinary case, where it is: the
        // level, the frame and the order are already what this asks for.
        apply(to: window, isActive: NSApp.isActive)
        nameSystemFullscreenCommand(entered: true)
        logGeometry(window, screen: screen, entranceMilliseconds: entranceMilliseconds)
    }

    /// Dims the display and grows the window from where it is to the
    /// display's frame, then takes the display.
    ///
    /// The window keeps its title bar through the growth, faded out before it
    /// starts, and becomes borderless only at the end, when it covers the display.
    /// Borderless at the start would square its corners in plain sight.
    ///
    /// The dim is a separate black window over the display, the menu bar and
    /// the Dock included, with the stream window raised above it. It is taken
    /// away once the window covers everything it covered.
    private static func beginEntrance(
        _ window: StreamPresentationWindow,
        screen: NSScreen,
        entrance: Entrance,
        updatePresentationState: @escaping @MainActor () -> Void
    ) {
        let id = ObjectIdentifier(window)
        let dim = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                           backing: .buffered, defer: false)
        dim.isReleasedWhenClosed = false
        dim.backgroundColor = .black
        dim.isOpaque = false
        dim.hasShadow = false
        dim.alphaValue = 0
        dim.animationBehavior = .none
        dim.level = systemSurfaceLevel
        dim.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        dim.isExcludedFromWindowsMenu = true
        dim.setFrame(screen.frame, display: false)
        dim.orderFront(nil)

        // Same level as the dim, ordered after it, so above it.
        window.level = systemSurfaceLevel
        window.contentAspectRatio = .zero
        window.resizeIncrements = NSSize(width: 1, height: 1)
        window.contentMinSize = .zero
        window.makeKeyAndOrderFront(nil)

        // The window grows on the display it was sized for. One that has been
        // dragged elsewhere during the connect starts from that display's
        // centre instead of travelling across two.
        let start: NSRect
        if screen.frame.intersects(window.frame) {
            start = window.frame
        } else {
            start = NSRect(x: (screen.frame.midX - window.frame.width / 2).rounded(),
                           y: (screen.frame.midY - window.frame.height / 2).rounded(),
                           width: window.frame.width, height: window.frame.height)
        }
        let titlebar = titlebarContainer(in: window)

        let driver = EntranceDriver { [weak window] elapsed in
            guard let window else { return false }
            let dimmed = min(elapsed / entranceDimDuration, 1)
            dim.alphaValue = entranceDimAlpha * (0.5 - 0.5 * cos(.pi * dimmed))
            let faded = min(elapsed / entranceFillDelay, 1)
            titlebar?.alphaValue = (1 - faded) * (1 - faded)
            guard elapsed >= entranceFillDelay else { return true }

            let filled = min((elapsed - entranceFillDelay) / entranceFillDuration, 1)
            window.setFrame(interpolate(start, screen.frame,
                                        entranceFillCurve(filled)),
                            display: true)
            guard filled >= 1 else { return true }
            finishEntrance(window, screen: screen,
                           updatePresentationState: updatePresentationState)
            return false
        }

        // Another app coming forward mid-entrance must not find the dim and
        // the stream sitting over it. The entrance ends where it would have,
        // and `apply` puts the picture behind that app.
        let resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let window,
                      let state = savedStates[id],
                      let screen = fullscreenScreen(for: state, window: window,
                                                    in: NSScreen.screens) else { return }
                finishEntrance(window, screen: screen,
                               updatePresentationState: updatePresentationState)
            }
        }

        entrances[id] = EntranceState(driver: driver, dim: dim,
                                      completion: entrance.completion,
                                      resignObserver: resignObserver)
        driver.start(on: window)
    }

    /// Ends an entrance by taking the display. Safe to call for a window with
    /// no entrance running.
    private static func finishEntrance(
        _ window: StreamPresentationWindow,
        screen: NSScreen,
        updatePresentationState: @MainActor () -> Void
    ) {
        guard let entrance = endEntrance(ObjectIdentifier(window)) else { return }
        takeDisplay(window, screen: screen,
                    updatePresentationState: updatePresentationState,
                    entranceMilliseconds: entrance.milliseconds,
                    uncover: { entrance.state.dim.orderOut(nil) })
        // The gate was built when the entrance began, and the screen-parameter
        // observer that rebuilds it is only installed by `takeDisplay`. A
        // display attached or removed while the window grew is in the list
        // now but not in the gate.
        refreshCursorEdgeAlignment(for: window)
        entrance.state.completion(true)
    }

    /// Stops an entrance's clock and its observer, leaving the dim on screen
    /// for the caller to take away at the right moment.
    private static func endEntrance(
        _ id: ObjectIdentifier
    ) -> (state: EntranceState, milliseconds: Int)? {
        guard let state = entrances.removeValue(forKey: id) else { return nil }
        NotificationCenter.default.removeObserver(state.resignObserver)
        return (state, state.driver.stop())
    }

    private static func interpolate(_ from: NSRect, _ to: NSRect,
                                     _ progress: Double) -> NSRect {
        let t = CGFloat(progress)
        return NSRect(x: from.minX + (to.minX - from.minX) * t,
                      y: from.minY + (to.minY - from.minY) * t,
                      width: from.width + (to.width - from.width) * t,
                      height: from.height + (to.height - from.height) * t)
    }

    /// The one rule for a fullscreen stream's window, and the only code that
    /// writes its frame, its level, its place in the window order, or the
    /// application's presentation options while this mode owns it.
    ///
    /// Two facts decide all of it: whether Serval is the front app, and whether
    /// this Mac has more than one display.
    ///
    /// | front app | displays | menu bar and Dock | order |
    /// |---|---|---|---|
    /// | yes | one | hidden by presentation options | in front |
    /// | yes | more than one | covered by the picture, on its display only | in front |
    /// | no | any | the system's, drawn over the picture | behind the front app |
    ///
    /// Presentation options are a property of the *active* application, so an
    /// inactive stream cannot hide anything and does not try. The Dock and the
    /// menu bar come back on their own the moment another app is in front,
    /// which is what a Command-Tab is for, and the picture covers them again on
    /// the way back.
    ///
    /// The bottom row is the same on one display and on four, and it is an
    /// ordinary window's: still on screen, so it stays in Mission Control, and
    /// Caracal hover capture can find it on a display the front app's windows
    /// leave uncovered. Holding `systemSurfaceLevel` while inactive would
    /// outrank every other app's window, so Command-Tabbing to an app whose
    /// window sat on the streamed display would bury that window under the
    /// picture. Dropping to the ordinary level is all that takes. The window
    /// server keeps a window's place in the order across a level change, and
    /// the app coming forward has already raised its windows, so the picture
    /// lands below exactly the windows that app brought forward: all of them
    /// after a Command-Tab, the clicked one after a click, and above everything
    /// else. Measured with two processes on macOS 27, with the level dropped
    /// from `didResignActiveNotification` as it is here. Ordering the window
    /// out instead would take it out of Mission Control and blank the display
    /// it was on.
    ///
    /// The frame is re-asserted on the same pass. A display arriving or leaving
    /// moves the origin of the global coordinate space, and the window keeps
    /// the rect it had, which is how a fullscreen stream ended up filling part
    /// of a display.
    ///
    /// Every event that can disturb any of this calls here: entry, activation,
    /// deactivation, the display list changing, and the window's own frame
    /// moving underneath the mode.
    private static func apply(to window: NSWindow, isActive: Bool) {
        let id = ObjectIdentifier(window)
        // `setFrame` below posts the move and resize notifications that call
        // this. One pass at a time makes that structural rather than a matter
        // of the second pass finding the frame already correct.
        guard !isApplying, var state = savedStates[id] else { return }
        isApplying = true
        defer { isApplying = false }

        let screens = NSScreen.screens
        guard let screen = fullscreenScreen(for: state, window: window,
                                            in: screens) else { return }

        let covers = isActive && screens.count > 1
        state.coversSystemSurfaces = covers
        let level: NSWindow.Level = covers ? systemSurfaceLevel : .normal

        // Raised before the frame moves and lowered after it, so the picture is
        // never both smaller than the display and below the menu bar in the
        // same composite.
        if window.level.rawValue < level.rawValue { window.level = level }
        if window.frame != screen.frame {
            ServalLog.event(
                .fullscreenState,
                "fullscreen frame re-pinned:"
                    + " from=\(NSStringFromRect(window.frame))"
                    + " to=\(NSStringFromRect(screen.frame))"
                    + " display=\(screen.displayID) entered=\(state.enteredDisplayID)"
                    + " screens=\(screens.count) active=\(isActive)")
            window.setFrame(screen.frame, display: true)
        }

        // Only when it changes. This runs on every screen-parameter
        // notification, and macOS posts one per frame for the length of an EDR
        // headroom ramp.
        //
        // Before the level drops below. Until the drop the picture is still
        // above the menu bar and the Dock, so hiding them can't show over it;
        // a drop first would put both over the picture until the hide lands.
        // `takeDisplay` relies on this order, and `exit` makes the same moves
        // in reverse.
        let options = covers ? state.presentationOptions : presentationOptions
        if isActive, NSApp.presentationOptions != options {
            NSApp.presentationOptions = options
        }
        if window.level.rawValue > level.rawValue { window.level = level }
        if isActive, !covers {
            dockHideWatch.start { requestDockHideAgain() }
        } else {
            dockHideWatch.stop()
        }

        let ordering: Ordering = isActive ? .front : .behind
        if state.ordering != ordering {
            // Every app switch, so Advanced Profiling only.
            if logsOrderingChanges {
                ServalLog.event(
                    .fullscreenState,
                    "fullscreen ordering: \(state.ordering) -> \(ordering)"
                        + " active=\(isActive) screens=\(screens.count)"
                        + " level=\(window.level.rawValue)")
            }
            state.ordering = ordering
            switch ordering {
            case .front:
                orderStreamBack(window)
            case .behind:
                // Nothing to order. The level drop above is what puts the
                // picture behind the app that just came forward.
                break
            }
        }
        savedStates[id] = state
        syncCompanionWindowLevel()
    }

    /// Hides a Dock that stayed on screen through the first request, which
    /// happens when the stream is chosen in Mission Control.
    ///
    /// macOS already holds the right options at that point, and setting the
    /// same value again leaves the Dock where it is. Changing the value and
    /// changing it back hides it about 50 ms later, measured on macOS 27. The
    /// interim value has to change the menu bar's mode too: `.hideDock` alone,
    /// or the same modes with `.disableAppleMenu` added, left the Dock drawn.
    ///
    /// One display only. With two, the same change made the Dock process bring
    /// the other display's app to the front.
    private static func requestDockHideAgain() {
        guard NSApp.isActive, NSScreen.screens.count == 1,
              NSApp.presentationOptions == presentationOptions else { return }
        ServalLog.event(.fullscreenState,
                        "Dock still on screen in fullscreen: asking it to hide again")
        NSApp.presentationOptions = interimPresentationOptions
        NSApp.presentationOptions = presentationOptions
    }

    /// Guards the one re-entrant path: `apply` moves the window, and moving the
    /// window is one of the things that calls `apply`.
    private static var isApplying = false

    /// The display a fullscreen stream belongs on right now.
    ///
    /// The one it entered on, whenever that display is connected, so unplugging
    /// a monitor mid-stream moves the picture to a display that exists and
    /// plugging it back in returns it. Falling back to the window's own screen
    /// rather than to `NSScreen.main` keeps a stream that has already moved
    /// where it is instead of hopping to whichever display macOS is calling
    /// main this second.
    private static func fullscreenScreen(for state: SavedState,
                                         window: NSWindow,
                                         in screens: [NSScreen]) -> NSScreen? {
        if state.enteredDisplayID != 0,
           let entered = screens.first(where: { $0.displayID == state.enteredDisplayID }) {
            return entered
        }
        return liveScreen(matching: window.screen, in: screens)
            ?? NSScreen.main
            ?? screens.first
    }

    /// Keeps an open Settings window on the right side of the stream after the
    /// stream changes which mechanism it hides the menu bar with.
    private static func syncCompanionWindowLevel() {
        SettingsWindowRegistry.visibleWindow()?.level = companionWindowLevel
    }

    /// Names the system's fullscreen command for the state this mode is in.
    ///
    /// AppKit writes that title from the window's own native fullscreen state,
    /// and the window never enters native fullscreen, so left alone the item
    /// reads "Enter Full Screen" while a stream is filling the display.
    private static func nameSystemFullscreenCommand(entered: Bool) {
        guard let mainMenu = NSApp.mainMenu else { return }
        let title = entered ? "Exit Full Screen" : "Enter Full Screen"
        for topLevelItem in mainMenu.items {
            guard let submenu = topLevelItem.submenu else { continue }
            for item in submenu.items
            where item.action == #selector(NSWindow.toggleFullScreen(_:))
                && item.title != title {
                item.title = title
            }
        }
    }

    /// Every event that can disturb the state ``apply(to:isActive:)`` owns.
    ///
    /// The last two are the invariant rather than a transition: while this mode
    /// owns the window, its frame is its display's frame. Anything that moves
    /// it, including a display arriving and taking the coordinate space with
    /// it, is corrected on the notification that move produces, whether or not
    /// Serval was told about the display in the first place.
    private static func observeFullscreenState(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        endFullscreenObservation(id)
        let center = NotificationCenter.default
        let resigned = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let window else { return }
                apply(to: window, isActive: false)
            }
        }
        let became = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let window else { return }
                apply(to: window, isActive: true)
            }
        }
        let screensChanged = center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let window else { return }
                // Frame first, so the gate below is built from the display the
                // window has actually ended up on.
                apply(to: window, isActive: NSApp.isActive)
                refreshCursorEdgeAlignment(for: window)
            }
        }
        let moved = center.addObserver(
            forName: NSWindow.didMoveNotification,
            object: window,
            queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let window else { return }
                apply(to: window, isActive: NSApp.isActive)
            }
        }
        let resized = center.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let window else { return }
                apply(to: window, isActive: NSApp.isActive)
            }
        }
        fullscreenObservers[id] = [resigned, became, screensChanged, moved, resized]
    }

    /// Apple documents `NSScreen.screens` as a live list that must not be
    /// cached across display reconfiguration. The gate itself is cheap to read
    /// on the mouse path, so only this notification rebuilds its passages.
    ///
    /// Built from the display ``apply(to:isActive:)`` just pinned the window to,
    /// not from the window's own screen, so the openings the cursor may leave
    /// through cannot describe a different display from the one being filled.
    private static func refreshCursorEdgeAlignment(for window: NSWindow) {
        let id = ObjectIdentifier(window)
        let screens = NSScreen.screens
        guard var state = savedStates[id],
              let screen = fullscreenScreen(for: state, window: window,
                                            in: screens) else { return }
        state.cursorEdgeAlignmentGate = CursorEdgeAlignmentGate(
            sourceFrame: screen.frame,
            displayFrames: screens.map(\.frame))
        savedStates[id] = state
    }

    /// Resolves a possibly stale `NSScreen` object into the current display
    /// list. The display ID is stable across a SwiftUI update; the frame fallback
    /// also supports screen objects whose device description has no ID.
    private static func liveScreen(matching requested: NSScreen?,
                                   in screens: [NSScreen]) -> NSScreen? {
        guard let requested else { return nil }
        if requested.displayID != 0,
           let match = screens.first(where: { $0.displayID == requested.displayID }) {
            return match
        }
        return screens.first(where: { $0.frame == requested.frame })
    }

    /// Restores the fullscreen stream without burying an open Settings window.
    private static func orderStreamBack(_ window: NSWindow) {
        guard let settings = SettingsWindowRegistry.visibleWindow(), settings !== window else {
            window.makeKeyAndOrderFront(nil)
            window.toolbar?.isVisible = false
            return
        }
        window.order(.below, relativeTo: settings.windowNumber)
    }

    private static func endFullscreenObservation(_ id: ObjectIdentifier) {
        for observer in fullscreenObservers.removeValue(forKey: id) ?? [] {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Puts the shared scene window back as it was before fullscreen, or at
    /// `restoringFrame` when leaving fullscreen straight for the browser.
    @discardableResult
    static func exit(
        _ window: NSWindow,
        restoringFrame: ((NSWindow, NSScreen) -> NSRect)? = nil,
        updatePresentationState: @MainActor () -> Void = {}
    ) -> Bool {
        let id = ObjectIdentifier(window)
        guard let state = savedStates.removeValue(forKey: id) else { return false }
        // Before anything below moves the window: the saved state is what every
        // observer checks for, and they are what would put a windowed frame
        // straight back to a display's size.
        endFullscreenObservation(id)
        dockHideWatch.stop()
        // An entrance still growing the window stops where it is and the rest
        // of this puts it back. The dim goes now, while the window is still
        // above it.
        let entrance = endEntrance(id)
        if let entrance {
            entrance.state.dim.orderOut(nil)
            ServalLog.event(.fullscreenState,
                            "fullscreen entrance cancelled after \(entrance.milliseconds) ms")
        }

        // The way in, backwards, and on screen throughout for the same reason.
        //
        // The picture is still covering the display, so the menu bar and the
        // Dock can be given back to the system now, underneath it, and neither
        // can draw over the stream in the meantime: the level goes up first, and
        // stays up until the frame comes down. Both surfaces then reappear as
        // the window uncovers them, in the one composite that also shrinks it,
        // rather than a frame or two ahead of it.
        window.level = systemSurfaceLevel
        NSApp.presentationOptions = state.presentationOptions
        window.collectionBehavior = state.collectionBehavior
        // Restore transparency before the style mask: AppKit builds the new
        // titlebar from the value held at this moment.
        window.titlebarAppearsTransparent = state.titlebarAppearsTransparent
        window.styleMask = state.styleMask
        window.title = state.title
        window.titleVisibility = state.titleVisibility
        window.isMovable = state.isMovable
        window.hasShadow = state.hasShadow
        window.contentView?.additionalSafeAreaInsets = state.additionalSafeAreaInsets
        (window as? StreamPresentationWindow)?.allowsUnconstrainedFullscreenFrame = false
        let targetFrame: NSRect
        if let restoringFrame,
           let screen = fullscreenScreen(for: state, window: window, in: NSScreen.screens)
               ?? window.screen ?? NSScreen.main {
            targetFrame = restoringFrame(window, screen)
        } else {
            targetFrame = windowedFrame(state.frame, for: window)
        }
        window.setFrame(targetFrame, display: true)
        // The cover is only needed while the picture is still over the menu bar.
        // Dropping it here, after the window is back at its own size, is the
        // last step of the same motion.
        window.level = state.level
        // The saved state is already gone, so this reads back `.normal`.
        syncCompanionWindowLevel()
        window.contentMinSize = state.contentMinSize
        if state.contentAspectRatio.width > 0, state.contentAspectRatio.height > 0 {
            window.resizeIncrements = state.resizeIncrements
            window.contentAspectRatio = state.contentAspectRatio
        } else {
            window.contentAspectRatio = .zero
            window.resizeIncrements = state.resizeIncrements
        }
        // The window comes back with no toolbar at all. Give the saved one back
        // before its visibility means anything, and only when SwiftUI has not
        // already attached a replacement of its own. Before the titlebar
        // container is touched below, because attaching a toolbar is what puts
        // a toolbar view inside that container.
        if window.toolbar == nil, let toolbar = state.toolbar {
            window.toolbar = toolbar
        }
        if let wasVisible = state.toolbarWasVisible {
            window.toolbar?.isVisible = wasVisible
        }
        // The container is a new view, built with the restored style mask, so
        // this is the previous one's state applied to its replacement. It is
        // the flicker-free starting point rather than the final word: whether a
        // stream shows its title bar belongs to pointer capture, and
        // `WindowConfigurator` re-applies that rule on the update this exit
        // triggers.
        if let wasHidden = state.titlebarContainerWasHidden {
            titlebarContainer(in: window)?.isHidden = wasHidden
        }
        if let window = window as? StreamPresentationWindow {
            window.allowsUnconstrainedFullscreenFrame = false
            window.enforcesLiveResizeMinimum = true
        }
        // Match entry: restore the SwiftUI safe area and toolbar inside the same
        // synchronous run as the geometry.
        updatePresentationState()
        window.contentView?.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        window.makeKeyAndOrderFront(nil)
        nameSystemFullscreenCommand(entered: false)
        ProcessInfo.processInfo.endActivity(state.automaticTerminationActivity)
        logExit(window, savedFrame: state.frame)
        if let entrance {
            // The title bar faded out with the dim, and nothing else brings it
            // back: the window never reported fullscreen, so leaving it gives
            // SwiftUI no change to redraw the chrome for.
            titlebarContainer(in: window)?.alphaValue = 1
            entrance.state.completion(false)
        }
        return true
    }

    /// The frame the window had before fullscreen, on a display that still
    /// exists.
    ///
    /// Returned untouched in every ordinary case, which is what keeps a window
    /// coming back to the exact pixel it left from. The saved frame is a rect in
    /// a coordinate space that a display leaving has since rewritten, and
    /// `setFrame` does not pull a frame onto a live display by itself, so
    /// nothing else would stop the browser returning to a display that is no
    /// longer there.
    private static func windowedFrame(_ saved: NSRect,
                                      for window: NSWindow) -> NSRect {
        let screens = NSScreen.screens
        guard !screens.contains(where: { $0.frame.intersects(saved) }) else {
            return saved
        }
        guard let screen = liveScreen(matching: window.screen, in: screens)
                ?? NSScreen.main ?? screens.first else { return saved }
        let visible = screen.visibleFrame
        var frame = saved
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX),
                             visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY),
                             visible.maxY - frame.height)
        ServalLog.event(
            .fullscreenState,
            "windowed frame moved onto a live display:"
                + " saved=\(NSStringFromRect(saved))"
                + " restored=\(NSStringFromRect(frame))"
                + " display=\(screen.displayID)")
        return frame
    }

    private static func titlebarContainer(in window: NSWindow) -> NSView? {
        window.standardWindowButton(.closeButton)?.superview?.superview
    }

    private static func logGeometry(_ window: NSWindow, screen: NSScreen,
                                    entranceMilliseconds: Int?) {
        let content = window.contentView?.frame ?? .zero
        let insets = screen.safeAreaInsets
        ServalLog.event(
            .fullscreenState,
            "custom fullscreen entered:"
                + (entranceMilliseconds.map { " entrance=\($0)ms" } ?? "")
                + " window=\(NSStringFromRect(window.frame))"
                + " screen=\(NSStringFromRect(screen.frame))"
                + " visible=\(NSStringFromRect(screen.visibleFrame))"
                + " safe={top:\(insets.top),left:\(insets.left),bottom:\(insets.bottom),right:\(insets.right)}"
                + " layout=\(NSStringFromRect(window.contentLayoutRect))"
                + " content=\(NSStringFromRect(content))"
                + " style=\(window.styleMask.rawValue)"
                + " keyable=\(window.canBecomeKey)"
                + " titlebarPresent=\(titlebarContainer(in: window) != nil)"
                + " toolbarVisible=\(window.toolbar?.isVisible ?? false)"
                + " level=\(window.level.rawValue)"
                + " behavior=\(window.collectionBehavior.rawValue)"
                + " presentation=\(NSApp.presentationOptions.rawValue)")
    }

    private static func logExit(_ window: NSWindow, savedFrame: NSRect) {
        ServalLog.event(
            .fullscreenState,
            "custom fullscreen exited: window=\(NSStringFromRect(window.frame))"
                + " saved=\(NSStringFromRect(savedFrame))"
                + " key=\(window.isKeyWindow) visible=\(window.isVisible)"
                + " keyable=\(window.canBecomeKey)"
                + " style=\(window.styleMask.rawValue)")
    }
}

/// Runs a fullscreen entrance from the display's refresh.
///
/// A display link rather than AppKit's frame animator: it steps at the panel's
/// own rate, up to 120 Hz, where the animator steps at 60, and it stops the
/// moment it is told to, which an exit mid-entrance needs. The starting
/// backdrop draws inside the layout pass each step's resize causes, so the
/// picture keeps up with the window.
@MainActor
private final class EntranceDriver: NSObject {
    /// Given the seconds since the first frame; returns false when finished.
    private let step: (CFTimeInterval) -> Bool
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval?
    private var lastElapsed: CFTimeInterval = 0

    init(step: @escaping (CFTimeInterval) -> Bool) {
        self.step = step
    }

    func start(on window: NSWindow) {
        let link = window.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120,
                                                        preferred: 120)
        // Common mode, so a tracking loop cannot hold the window mid-growth.
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Stops the clock and says how long it ran, in milliseconds.
    @discardableResult
    func stop() -> Int {
        link?.invalidate()
        link = nil
        return Int((lastElapsed * 1000).rounded())
    }

    @objc private func tick(_ link: CADisplayLink) {
        // The time this frame will be on screen, so each step is placed where
        // the curve says it should be when it is seen.
        let now = link.targetTimestamp
        let startedAt = self.startedAt ?? now
        self.startedAt = startedAt
        lastElapsed = now - startedAt
        if !step(lastElapsed) {
            stop()
        }
    }
}

/// A cubic Bézier timing curve through (0, 0) and (1, 1), as CSS and Core
/// Animation define one, evaluated at any point. `CAMediaTimingFunction` can
/// only be handed to Core Animation, and the entrance steps its own frames.
struct CubicBezierEasing {
    private let x1: Double, y1: Double, x2: Double, y2: Double

    init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        self.x1 = x1; self.y1 = y1; self.x2 = x2; self.y2 = y2
    }

    func callAsFunction(_ progress: Double) -> Double {
        guard progress > 0 else { return 0 }
        guard progress < 1 else { return 1 }
        return Self.sample(parameter(forX: progress), y1, y2)
    }

    /// One coordinate of the curve at parameter `t`.
    private static func sample(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t
    }

    private static func slope(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * p1 + 6 * u * t * (p2 - p1) + 3 * t * t * (1 - p2)
    }

    /// Newton's method, falling back to bisection where the slope is too flat
    /// to trust. x is monotonic in t for control points inside [0, 1].
    private func parameter(forX x: Double) -> Double {
        var t = x
        for _ in 0..<8 {
            let error = Self.sample(t, x1, x2) - x
            if abs(error) < 1e-6 { return t }
            let derivative = Self.slope(t, x1, x2)
            guard abs(derivative) > 1e-6 else { break }
            t -= error / derivative
        }
        var low = 0.0, high = 1.0
        t = x
        for _ in 0..<32 {
            let value = Self.sample(t, x1, x2)
            if abs(value - x) < 1e-6 { break }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return t
    }
}

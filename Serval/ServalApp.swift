import AppKit
import MoonlightCore
import SwiftUI

/// One set of observable objects for the AppKit-owned main window, SwiftUI
/// commands, and the SwiftUI-owned Settings scene.
@MainActor
private enum ServalRuntime {
    static let preferences = StreamPreferences.shared
    static let inputPreferences = InputPreferences.shared
    static let model = AppModel.makeLive()
}

@main
struct ServalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var preferences = ServalRuntime.preferences
    @State private var inputPreferences = ServalRuntime.inputPreferences
    @State private var model = ServalRuntime.model

    var body: some Scene {
        // The main window is created by AppDelegate so its concrete NSWindow
        // type can opt out of AppKit's titled-window frame constraint during
        // custom fullscreen. Settings remains a SwiftUI scene so the system
        // keeps its ordinary Settings command and window lifecycle.
        Settings {
            SettingsView(preferences: preferences,
                         inputPreferences: inputPreferences,
                         model: model)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .systemServices) {}

            // Keep the Settings item supplied by the `Settings` scene. The
            // stream closes that scene's registered window only when AppKit
            // begins fullscreen, rather than replacing the menu command or
            // coupling Settings to stream startup.
            CommandMenu("Stream") {
                // No fullscreen item here. The system's own View ▸ Enter Full
                // Screen is the one entry, because only a system-provided item
                // may carry the Globe modifier that draws the chord: AppKit
                // refuses `NSEventModifierFlagFunction` from any item an app
                // builds. `StreamPresentationWindow.toggleFullScreen(_:)` turns
                // that command into Serval's own fullscreen.
                Button("Release Control") {
                    model.activeStream?.releasePointer()
                }
                // One chord, deliberately simple, until a real binding model
                // replaces it.
                //
                // While a stream window is key the input controller answers
                // this chord itself, before AppKit gets as far as matching key
                // equivalents. The menu item is here to be discoverable and to
                // show the shortcut, and it catches the case where the stream
                // is on screen but not the key window.
                //
                // Enabled for any active stream rather than only a running
                // one. Disabled menu items do not consume their shortcut, so
                // during connect and teardown Command-U fell through to the
                // responder chain and typed itself into whatever field had
                // focus, repeating for as long as it was held.
                .keyboardShortcut("u", modifiers: .command)
                .disabled(model.activeStream == nil)

                Divider()

                Button(preferences.showStatistics ? "Hide Stats Overlay" : "Show Stats Overlay") {
                    preferences.showStatistics.toggle()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button(preferences.caracalMic ? "Disable Caracal Chat" : "Enable Caracal Chat") {
                    let enabled = !preferences.caracalMic
                    preferences.caracalMic = enabled
                    model.activeStream?.setMicrophoneEnabled(enabled)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                // No key equivalent. Command-W already ends a stream, through
                // the window's close guard and the same hold, so a second chord
                // for the same thing only sat next to chords a game uses.
                Button("Stop Streaming") {
                    model.endStream(stopHostSession: true)
                }
                .disabled(model.activeStream == nil)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: NSWindowController?
    private var mainWindowDelegate: StreamPresentationWindowDelegate?
    private var mainWindowCloseObserver: (any NSObjectProtocol)?

    /// Control URLs that arrived before the log was open, drained once it is.
    private var urlsAwaitingLaunch: [URL] = []
    private var hasFinishedLaunching = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
        NSWindow.allowsAutomaticWindowTabbing = false
        discardSavedWindowState()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    /// Removes any `Saved Application State` snapshot left behind by a force
    /// quit or crash. Stream fullscreen shares the browser's `NSWindow`, so a
    /// saved state captured mid-stream would otherwise restore a display-sized
    /// host browser on the next launch.
    private func discardSavedWindowState() {
        guard let library = FileManager.default.urls(
            for: .libraryDirectory, in: .userDomainMask
        ).first else { return }
        let savedState = library.appendingPathComponent(
            "Saved Application State", isDirectory: true)
        try? FileManager.default.removeItem(at: savedState)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Open the main log for this run and prune old session files before
        // anything else can want to write a diagnostic line.
        ServalLog.onLaunch()
        // Load the host list and mint the identity now rather than when the
        // browser view mounts: a launch driven by an intent or a control URL
        // may never show the browser, and its first question is about a host.
        // `liveAppModel()` awaits this same task before any intent resolves.
        ServalRuntime.model.ensureStarted()

        // Serval is always dark, whatever the system is set to. Setting
        // it on NSApp rather than per view covers the pieces SwiftUI does not
        // draw itself: sheets, menus, alerts, and the title bar.
        NSApp.appearance = NSAppearance(named: .darkAqua)

        showMainWindow()
        watchScreenParameters()

        // The Crate drive: its socket, and the cleanup of anything an earlier
        // run left behind, which after a force quit is a stale socket file and
        // possibly a drive still mounted from an older build. Nothing is
        // mounted here; the first stream does that.
        CrateDrive.shared.launch()
        // Wakes the WiFi FastLane helper now, so launchd has it running before
        // the first Wi-Fi stream asks it for the radio. Started on demand by
        // that request instead, it spent the stream's first moments launching
        // and restoring awdl0 before it could take it down.
        Task { @MainActor in
            if AWDLSuppression.isEnabled { _ = await AWDLSuppression.shared.probe() }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { _ in
            // They may have just come back from turning the drive on.
            Task { @MainActor in
                await CrateDrive.shared.refreshAvailability()
            }
        }

        hasFinishedLaunching = true
        let queued = urlsAwaitingLaunch
        urlsAwaitingLaunch = []
        for url in queued { ControlURL.deliver(url) }
    }

    /// Creates Serval's one main window. `NSHostingController` still installs
    /// the root view's SwiftUI toolbar into this AppKit-owned window, while the
    /// concrete window subclass can override the frame constraint that clips a
    /// titled SwiftUI scene window below a MacBook camera housing.
    private func showMainWindow() {
        let root = AnyView(
            ContentView(model: ServalRuntime.model)
                .environment(ServalRuntime.preferences))
        let hostingController = NSHostingController(rootView: root)
        // This AppKit window and PermanentHostSplitView own their size limits.
        // The default `.standardBounds` asks the representable for a SwiftUI
        // fitting size and writes that result back to `contentMinSize`, which
        // made the window spring to the split view's ideal width after every
        // attempted shrink.
        hostingController.sizingOptions = []
        let window = StreamPresentationWindow(contentViewController: hostingController)
        window.title = "Serval"
        window.toolbarStyle = .unified
        // The browser has no fullscreen: its green button is an ordinary zoom
        // and AppKit offers no fullscreen command for a window that cannot
        // enter one. A stream turns this on for as long as it can use it, in
        // `StreamController.updateFullscreenCapability()`.
        window.collectionBehavior.remove(.fullScreenPrimary)
        window.collectionBehavior.remove(.fullScreenAuxiliary)
        window.collectionBehavior.insert(.fullScreenNone)
        // Serval has one window and no command that opens a second, so window
        // tabs are unreachable. Saying so takes AppKit's Show Tab Bar, Show All
        // Tabs and Merge All Windows commands out of the menu bar instead of
        // leaving three entries that can never do anything.
        window.tabbingMode = .disallowed
        // Browser and stream use the same title-bar geometry. Establish it
        // before the window is ever shown so presenting the starting stream
        // view does not rebuild the frame view or move its content.
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = false
        window.titlebarSeparatorStyle = .none
        // The browser is built from native visual-effect surfaces and remains
        // non-opaque. Keep a real window color behind the title bar, though:
        // AppKit uses it while the browser's explicit toolbar material is
        // installed, and the detail surface still samples behind the window.
        window.isOpaque = false
        window.backgroundColor = .windowBackgroundColor
        window.identifier = NSUserInterfaceItemIdentifier("ServalMainWindow")
        window.isRestorable = false
        window.restorationClass = nil
        window.isReleasedWhenClosed = false
        window.contentMinSize = HostBrowserLayout.minimumContentSize()

        // Stream fullscreen deliberately reuses this window and replaces its
        // frame with the physical display. Persisting that shared frame made a
        // quit from fullscreen reopen the next process as a screen-sized host
        // browser. Cross-launch size and position are intentionally disposable,
        // and so is a size the browser is dragged to: AppModel puts this same
        // frame back after every stream (`HostBrowserLayout.launchFrame`).
        if let screen = window.screen ?? NSScreen.main {
            window.setFrame(HostBrowserLayout.launchFrame(for: window, on: screen),
                            display: false)
        } else {
            window.setContentSize(HostBrowserLayout.defaultContentSize)
            window.center()
        }
        HostBrowserLayout.enforceMinimumContentSize(on: window)

        // A stream is sized for the display this window is on.
        ServalRuntime.preferences.mainWindow = window

        let controller = NSWindowController(window: window)
        let windowDelegate = StreamPresentationWindowDelegate()
        mainWindowController = controller
        mainWindowDelegate = windowDelegate
        window.delegate = windowDelegate
        closeSettingsWithMainWindow(window)
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    /// Closing the main window is a quit: a stream blocks the close outright
    /// (`WindowCloseGuard`), so the only window that reaches here is the host
    /// browser, and Serval has no command that opens a second one. Take the
    /// Settings window with it, which is the one window that could otherwise
    /// keep an unreachable app running.
    ///
    /// The notification rather than the window delegate: `WindowCloseGuard`
    /// replaces that delegate for the length of every stream.
    private func closeSettingsWithMainWindow(_ window: NSWindow) {
        mainWindowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                SettingsWindowRegistry.closeWithMainWindow()
            }
        }
    }

    /// How many screen-parameter changes this run has seen. Read into every
    /// negotiation record, so a breadcrumb says whether the app had been told
    /// anything about the display before it decided about HDR.
    static private(set) var screenParameterChanges = 0

    private var screenParameterObserver: (any NSObjectProtocol)?

    /// How long the notifications must stop for before the reading is written.
    ///
    /// macOS posts `didChangeScreenParametersNotification` once per frame while
    /// EDR headroom ramps, so an unthrottled line per notification is a line
    /// every 15 to 17 ms. Measured, that was 738 of the 907 lines in the app
    /// log, 81% of the file, and 807 of 1,314 unified-log lines in a
    /// twenty-minute window.
    ///
    /// The collapse in `DiagnosticsLog` cannot help here: consecutive readings
    /// differ in the fourth decimal, so no two lines are ever identical. What is
    /// worth recording is where the ramp settled and how far it travelled, which
    /// is what one trailing-edge line says.
    private static let screenSettleDelay = Duration.milliseconds(250)

    /// Notifications seen since the last line was written.
    private var screenChangesPending = 0
    /// The one settle task for the current burst, and the deadline it waits
    /// for. Re-arming moves the deadline instead of replacing the task.
    private var screenSettleTask: Task<Void, Never>?
    private var screenSettleDeadline: ContinuousClock.Instant = .now

    /// Logs the display's extended-range reading once each time the screen
    /// parameters settle. **Advanced Profiling only**, and nothing outside this
    /// logging reads it.
    ///
    /// - `potential` tracks the System Settings HDR switch. A freshly launched
    ///   process reads 9.9349 with HDR on and exactly 1.0000 with it off, on
    ///   the same display.
    /// - Switching HDR off posts the notification but does not move the values.
    ///   Serval logged "settled after 2 notifications" with `potential`
    ///   unchanged at 9.9349 across an HDR-off toggle.
    ///
    /// A plain AppKit process behaves identically: it sees the off-to-on
    /// transition immediately and does not see on-to-off at all. macOS reports
    /// headroom becoming available and not headroom being withdrawn, and the
    /// direction it misses is the harmless one — a stale "HDR available" costs
    /// a wrong request that still shows a correct SDR picture (with Caracal
    /// Color on, HDR highlights above white are cut off), while the
    /// direction that would cost a user their HDR works.
    private func watchScreenParameters() {
        guard StreamPreferences.shared.advancedProfiling else { return }
        screenParameterObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                Self.screenParameterChanges += 1
                self?.noteScreenChange()
            }
        }
        Self.logScreenReading("at launch", collapsed: 0)
    }

    /// Counts one notification and pushes the settle deadline out, so the line
    /// lands once the burst stops rather than once per frame of it.
    ///
    /// One timer for the whole burst, re-armed by moving a deadline, rather
    /// than a fresh `Task` per notification. macOS posts this once per frame
    /// while EDR headroom ramps: a single ramp is 116 to 120 notifications, so
    /// a burst would mean that many task allocations and cancellations on the
    /// main actor. Measured that way, every main-thread stall of 50 ms or more
    /// in a five-minute session — 22 of them, worst 97.9 ms — fell inside one
    /// of these bursts.
    @MainActor
    private func noteScreenChange() {
        screenChangesPending += 1
        screenSettleDeadline = .now + Self.screenSettleDelay
        guard screenSettleTask == nil else { return }
        screenSettleTask = Task { [weak self] in
            while let deadline = self?.screenSettleDeadline, .now < deadline {
                try? await Task.sleep(until: deadline)
            }
            guard let self else { return }
            self.screenSettleTask = nil
            let collapsed = self.screenChangesPending
            self.screenChangesPending = 0
            Self.logScreenReading("screen parameters settled", collapsed: collapsed)
        }
    }

    /// One line per settled reading, in the same shape the negotiation
    /// breadcrumb uses, so the two can be compared directly.
    ///
    /// - Parameter collapsed: how many notifications this line stands for.
    static func logScreenReading(_ occasion: String, collapsed: Int) {
        let readings = NSScreen.screens.map { screen in
            String(format: "%@ current=%.4f potential=%.4f reference=%.4f",
                   screen.localizedName,
                   screen.maximumExtendedDynamicRangeColorComponentValue,
                   screen.maximumPotentialExtendedDynamicRangeColorComponentValue,
                   screen.maximumReferenceExtendedDynamicRangeColorComponentValue)
        }
        let burst = collapsed > 1 ? " after \(collapsed) notifications" : ""
        ServalLog.event(.screenParametersChanged,
                      "\(occasion)\(burst) (\(screenParameterChanges) so far): "
                      + readings.joined(separator: " | "))
    }

    /// Where `serval://` URLs arrive, rather than a SwiftUI `onOpenURL` on the
    /// window's content.
    ///
    /// `onOpenURL` only fires once the scene's view is mounted, and a URL that
    /// launches the app arrives before that: a cold launch logs `APP-001` and
    /// then nothing, no `CTL-001` line and no reply file, on both a background
    /// (`open -g`) and a foreground launch, while the same URL against an
    /// already-running app is answered every time. That would silently break
    /// automation, whose whole point is driving an app that may not be running
    /// yet. AppKit calls this regardless of what any scene has mounted, so it
    /// is the one delivery point that cannot be raced. There is no `onOpenURL`
    /// modifier alongside it, because two live paths would hand the same URL to
    /// `ControlURL` twice.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard hasFinishedLaunching else {
            // Before `applicationDidFinishLaunching` there is no log to reply
            // into: `ServalLog.onLaunch` truncates the app log, so an answer
            // written now would be discarded a moment later.
            urlsAwaitingLaunch.append(contentsOf: urls)
            return
        }
        for url in urls { ControlURL.deliver(url) }
    }

    /// Quit when the main window is actually closed, not merely off screen.
    ///
    /// AppKit's deferred check behind this answer counts visible windows, not
    /// closed ones: on macOS 26, `-[NSApplication terminate:]` arrives from
    /// `_scheduleCheckForTerminateAfterLastWindowClosed` with no
    /// `-[NSWindow close]` anywhere on any stack (verified under lldb). A
    /// fullscreen window taken off screen mid-stream would then read as "last
    /// window closed" and quit the app: the stream stops through the
    /// deliberate-leave path and the helper is orphaned. Custom fullscreen
    /// leaves its window on screen while Serval is inactive, and the guard
    /// covers any other route that takes a fullscreen window off screen. A
    /// minimised window is not visible either. Neither is closed, and neither
    /// is a reason to quit.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let main = mainWindowController?.window else { return true }
        return !(StreamFullscreenMode.isActive(main) || main.isMiniaturized)
    }

    /// Answers a quit request that something else wants to take over.
    ///
    /// True means a running stream has it: Command-Q is being waited out, or
    /// the host is being told to close the session, and whichever it is will ask to
    /// terminate again itself when it is done. False means quit now.
    ///
    /// Command-Q cannot be stopped by the event monitor. The log settled that:
    /// the monitor saw the keystroke, every interception condition was true, it
    /// returned nil, and the app quit anyway. AppKit matches menu key
    /// equivalents ahead of local monitors, so the veto has to happen where the
    /// menu action lands, which is here.
    static var deferQuit: (() -> Bool)?

    /// The teardown of a stream that has already left the screen, while it is
    /// still running. Nil the rest of the time.
    static var pendingTeardown: (() -> Task<Void, Never>?)?

    /// Unmounts the Crate drive and removes its socket. A force quit skips
    /// this, and the next launch does the same cleanup instead.
    func applicationWillTerminate(_ notification: Notification) {
        CrateDrive.shared.shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.deferQuit?() == true { return .terminateCancel }
        // A session that is off screen but not yet done letting go. The window
        // is gone and the browser is back, so nothing above defers the quit,
        // but the host cancel may still be on its way out; terminating through
        // it strands the game running on the host, which is the one thing the
        // stop existed to prevent. Bounded by that cancel's own 1.5-second
        // race, so waiting here cannot hang a quit.
        if let teardown = Self.pendingTeardown?() {
            Task {
                await teardown.value
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        return .terminateNow
    }
}

/// Sits in front of SwiftUI's own window delegate to answer `windowShouldClose`,
/// and forwards everything else to it untouched.
///
/// While a stream is running the answer is always no. Command-W is turned into
/// leaving the stream, which returns to the host browser in the same window;
/// closing the window outright would take the app with it.
///
/// Command-W is a menu key equivalent for the same reason Command-Q is, so the
/// event monitor cannot stop it either. Replacing SwiftUI's delegate outright
/// would break whatever else it does, so this proxies.
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    // Touched only on the main thread: AppKit calls delegate methods there, and
    // this object is created there. `nonisolated(unsafe)` rather than an actor
    // annotation because `responds(to:)` and `forwardingTarget(for:)` are
    // nonisolated in the SDK and an override cannot add isolation.
    private nonisolated(unsafe) weak var next: (any NSWindowDelegate)?
    private nonisolated(unsafe) let shouldBlock: () -> Bool
    private nonisolated(unsafe) let onBlocked: () -> Void
    private nonisolated(unsafe) let onCloseButton: () -> Void
    private nonisolated(unsafe) let onZoomButton: () -> Void

    init(next: (any NSWindowDelegate)?, shouldBlock: @escaping () -> Bool,
         onBlocked: @escaping () -> Void,
         onCloseButton: @escaping () -> Void,
         onZoomButton: @escaping () -> Void) {
        self.next = next
        self.shouldBlock = shouldBlock
        self.onBlocked = onBlocked
        self.onCloseButton = onCloseButton
        self.onZoomButton = onZoomButton
    }

    /// The window is never closed out from under a running stream, but the two
    /// ways of asking mean different things.
    ///
    /// The chord is held, because Command-W sits next to chords a game uses and
    /// gets pressed by accident. The close button is clicked, deliberately, on
    /// a pointer the user had to free first, and there is nothing to hold: a
    /// hold prompt waiting for a key-up that a mouse click will never produce
    /// is a button that does nothing. So the button ends the stream directly,
    /// through the same path as Stop Streaming, which tells the host to close
    /// the app before anything here goes away.
    ///
    /// Either way the answer is no and the window stays: leaving a stream puts
    /// the host browser back in this window, and closing the last window would
    /// take the app with it.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if shouldBlock() {
            if Self.isFromKeyboard { onBlocked() } else { onCloseButton() }
            return false
        }
        return next?.windowShouldClose?(sender) ?? true
    }

    /// Keeps the green button itself standard and intercepts its standard zoom
    /// operation at the public delegate hook. Replacing the button's target and
    /// action was not stable: SwiftUI rebuilt the title bar, AppKit's private
    /// `_zoomToScreen` action returned, and its animated resize crashed while
    /// the stream's aspect constraint was active.
    ///
    /// Never zooms, for as long as a stream owns this window. This guard exists
    /// only then, so its presence is the condition. Once the stream can go
    /// fullscreen the green button is the fullscreen button and AppKit does not
    /// ask about zooming at all; before that, the answer is no rather than a
    /// window snapped to the screen around a connecting stream's loading view.
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        onZoomButton()
        return false
    }

    /// Whether the close came from the keyboard, which is the event AppKit is
    /// dispatching at the moment it asks. A click on the button leaves a mouse
    /// event here instead.
    private nonisolated static var isFromKeyboard: Bool {
        // AppKit asks its window delegate on the main thread, which is the main
        // actor; the override cannot say so, so it is asserted here.
        MainActor.assumeIsolated {
            switch NSApp.currentEvent?.type {
            case .keyDown, .keyUp, .flagsChanged: true
            default: false
            }
        }
    }

    /// Puts SwiftUI's delegate back when the stream view leaves this window.
    @MainActor
    func restoreDelegate(on window: NSWindow) {
        guard window.delegate === self else { return }
        window.delegate = next
    }

    override nonisolated func responds(to selector: Selector!) -> Bool {
        if super.responds(to: selector) { return true }
        return next?.responds(to: selector) ?? false
    }

    override nonisolated func forwardingTarget(for selector: Selector!) -> Any? { next }
}

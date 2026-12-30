import AppKit
import MoonlightCore
import SwiftUI

/// The size contract for the custom host browser.
///
/// The detail view needs 480 points to lay out its header and controls, and the
/// host list remains useful down to 210. The browser window stops at a roomier
/// 800 by 500 instead of exposing that bare layout limit to the user. As the
/// window narrows, the split delegate also reduces the sidebar's legal maximum
/// before taking space from the detail pane.
enum HostBrowserLayout {
    static let minimumHostListWidth: CGFloat = 210
    static let preferredHostListWidth: CGFloat = 232
    static let maximumHostListWidth: CGFloat = 300
    static let minimumDetailWidth: CGFloat = 480
    static let minimumDetailHeight: CGFloat = 420
    static let minimumWindowWidth: CGFloat = 800
    static let minimumWindowHeight: CGFloat = 500
    static var defaultContentSize: NSSize { minimumContentSize() }

    /// The frame a fresh launch opens at, placed on `screen`: the default
    /// content size where `NSWindow.center()` puts it, which is centered across
    /// the visible frame with a quarter of the spare height above it (measured
    /// against `center()`). Worked out here rather than by calling `center()`
    /// so the end of a stream can animate to it.
    @MainActor
    static func launchFrame(for window: NSWindow, on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        var frame = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: defaultContentSize))
        frame.origin.x = (visible.midX - frame.width / 2).rounded()
        frame.origin.y = (visible.maxY - frame.height
            - max(0, visible.height - frame.height) / 4).rounded()
        return window.constrainFrameRect(frame, to: screen)
    }

    static func minimumContentSize(dividerThickness: CGFloat = 1) -> NSSize {
        let layoutWidth = minimumHostListWidth + dividerThickness + minimumDetailWidth
        return NSSize(width: max(layoutWidth, minimumWindowWidth),
                      height: max(minimumDetailHeight, minimumWindowHeight))
    }

    /// Applies the browser minimum and repairs an older saved frame that is
    /// already smaller. Keep the top edge fixed so restoring a narrow frame
    /// does not make the title bar jump.
    @MainActor
    static func enforceMinimumContentSize(on window: NSWindow,
                                          dividerThickness: CGFloat = 1) {
        let minimum = minimumContentSize(dividerThickness: dividerThickness)
        if let presentationWindow = window as? StreamPresentationWindow {
            presentationWindow.setLiveResizeMinimumContentSize(minimum)
            presentationWindow.enforcesLiveResizeMinimum = true
        }
        window.contentMinSize = minimum
        // `contentMinSize` is the source of truth for the layout, while the
        // explicit frame minimum makes the interactive resize stop independent
        // of hosting-controller constraint updates.
        window.minSize = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: minimum)).size

        let contentSize = window.contentRect(forFrameRect: window.frame).size
        let requiredSize = NSSize(width: max(contentSize.width, minimum.width),
                                  height: max(contentSize.height, minimum.height))
        guard requiredSize != contentSize else { return }

        var requiredFrame = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: requiredSize))
        requiredFrame.origin = NSPoint(x: window.frame.minX,
                                       y: window.frame.maxY - requiredFrame.height)
        if let screen = window.screen {
            requiredFrame = window.constrainFrameRect(requiredFrame, to: screen)
        }
        window.setFrame(requiredFrame, display: true)
    }
}

struct ContentView: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(StreamPreferences.self) private var preferences

    var body: some View {
        // The browser, loading view, and live stream are one scene and one
        // NSWindow. Keeping the browser mounted preserves its exact frame
        // while the stream covers it.
        ZStack {
            browser
                // The browser's blurs sample the desktop. Visible under
                // fullscreen video, they cost 24 drawing passes per frame,
                // enough to overheat a fanless Mac in three minutes. Don't
                // animate this: the closing dissolve fades the stream over a
                // browser that is already opaque.
                .opacity(model.activeStream?.hasStreamed == true ? 0 : 1)
                .allowsHitTesting(model.activeStream == nil)
                .accessibilityHidden(model.activeStream != nil)

            if let stream = model.activeStream {
                StreamWindow(
                    controller: stream,
                    preferences: preferences,
                    onExit: { model.endStream(stopHostSession: $0) },
                    restoreWindow: { window, wasFullscreen in
                        model.resetBrowserWindowFrame(
                            on: window,
                            animated: !reduceMotion && !wasFullscreen)
                    })
                    .zIndex(1)
                    // The browser never leaves the hierarchy, so fading this
                    // one opaque layer performs a true dissolve in either
                    // direction without animating either layout.
                    .transition(StreamCrossfadeMotion.transition(
                        reduceMotion: reduceMotion))
            }
        }
        // The toolbar belongs to this root, so fullscreen must ignore its
        // safe area here rather than only inside the nested stream view.
        .ignoresSafeArea(.all,
                         edges: model.activeStream?.isFullscreen == true ? .all : [])
        .toolbar {
            // Keep one real flexible item ahead of the action. Relying on the
            // semantic placement alone let SwiftUI put its rebuilt item at the
            // leading edge after an occasional title-bar reconstruction.
            ToolbarSpacer(.flexible, placement: .primaryAction)
            ToolbarItem(id: "serval.primary-action", placement: .primaryAction) {
                primaryToolbarButton
            }
        }
        // The non-opaque AppKit window has no implicit toolbar fill. Give the
        // browser title bar its own material, then remove that material while
        // the stream draws video beneath the transparent title bar.
        .toolbarBackground(.regularMaterial, for: .windowToolbar)
        .toolbarBackgroundVisibility(model.activeStream == nil ? .visible : .hidden,
                                     for: .windowToolbar)
        .toolbarVisibility(model.activeStream?.isFullscreen == true ? .hidden : .visible,
                           for: .windowToolbar)
        .animation(nil, value: model.activeStream?.isFullscreen)
    }

    private var browser: some View {
        PermanentHostSplitView(model: model, isActive: model.activeStream == nil)
        .preferredColorScheme(.dark)
        .background(BrowserVisibilityReporter(
            suppressed: model.activeStream != nil,
            rememberWindow: { model.rememberBrowserWindow($0) },
            report: { model.setBrowserVisible($0) }))
        .task {
            await model.start()
            model.startBrowserVisibilityIfUnreported()
        }
        .onDisappear {
            model.setBrowserVisible(false)
        }
        .sheet(item: $model.pairingAttempt) { attempt in
            PairingSheet(model: model, attempt: attempt)
        }
        .sheet(isPresented: $model.addHostPresented, onDismiss: { model.startPendingPairing() }) {
            AddHostSheet(model: model, dismiss: { model.addHostPresented = false })
        }
        .alert("Serval cannot pair with anything",
               isPresented: .constant(model.identityFailure != nil)) {
            Button("OK") { model.dismissIdentityFailure() }
        } message: {
            Text(model.identityFailure ?? "")
        }
        .alert("Jumpstart did not start",
               isPresented: .constant(model.jumpstartFailure != nil)) {
            Button("OK") { model.dismissJumpstartFailure() }
        } message: {
            Text(model.jumpstartFailure ?? "")
        }
    }

    private var primaryToolbarButton: some View {
        let stream = model.activeStream
        let isStreaming = stream != nil
        return Button(role: isStreaming ? .destructive : nil) {
            if let stream {
                model.endStream(stopHostSession: !stream.phase.isEnded)
            } else {
                model.addHostPresented = true
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isStreaming ? "stop.fill" : "key.radiowaves.forward")
                    .contentTransition(.symbolEffect(.replace))
                Text(isStreaming ? "End Stream" : "Pair")
                    .contentTransition(.opacity)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
        }
        .accessibilityLabel(isStreaming ? "End Stream" : "Pair")
        .help(isStreaming ? "End the stream and go back to the host page"
                          : "Pair with a host")
        .animation(.easeInOut(duration: 0.24), value: isStreaming)
    }
}

/// A plain AppKit split view, with none of SwiftUI's navigation or toolbar
/// behavior attached to it.
///
/// The hosted views are the same host list and detail pane as before. Only the
/// layout owner changes: `NSSplitView` draws and tracks the divider, while its
/// delegate assigns both panes' frames directly so the left pane stays visible
/// and strictly within `210...300` points across every window or fullscreen
/// resize.
///
/// Each SwiftUI host sits inside a plain AppKit pane. The panes follow the
/// window on every step; the hosts keep one size while a stream covers them
/// and while the window animates back. With both laid out & measured on every
/// step, a step cost 6.5 to 8 ms of main-thread time. It's 4 to 5.6 now.
private struct PermanentHostSplitView: NSViewRepresentable {
    let model: AppModel
    let isActive: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    /// The split view fills what it is offered. Without this SwiftUI asks Auto
    /// Layout for a fitting size, which solves every constraint in both panes
    /// again on each step of a window resize.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HostSplitView,
                      context: Context) -> CGSize? {
        let fallback = HostBrowserLayout.defaultContentSize
        let size = proposal.replacingUnspecifiedDimensions(by: fallback)
        return CGSize(width: size.width.isFinite ? size.width : fallback.width,
                      height: size.height.isFinite ? size.height : fallback.height)
    }

    func makeNSView(context: Context) -> HostSplitView {
        let splitView = HostSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.coordinator = context.coordinator
        splitView.delegate = context.coordinator
        splitView.addArrangedSubview(context.coordinator.hostListPane)
        splitView.addArrangedSubview(context.coordinator.hostDetailSurface)
        context.coordinator.splitView = splitView
        context.coordinator.browserIsActive = isActive
        splitView.browserIsActive = isActive
        context.coordinator.applyLayout(in: splitView)
        return splitView
    }

    func updateNSView(_ splitView: HostSplitView, context: Context) {
        context.coordinator.update(model: model)
        let becameActive = !splitView.browserIsActive && isActive
        context.coordinator.browserIsActive = isActive
        splitView.browserIsActive = isActive
        if becameActive {
            context.coordinator.resetSidebarWidth(in: splitView)
        } else {
            context.coordinator.applyLayout(in: splitView)
        }
    }

    @MainActor
    final class HostSplitView: NSSplitView {
        weak var coordinator: Coordinator?

        var browserIsActive = false {
            didSet {
                guard oldValue != browserIsActive else { return }
                updateWindowMinimumState()
            }
        }

        private var displayArrangement = ""
        private var displaysChangedAt: TimeInterval?
        private var windowObservers: [any NSObjectProtocol] = []
        private weak var observedWindow: NSWindow?
        private var isRestoringDisplayChangeFrame = false
        private static let displayChangeWindow: TimeInterval = 10

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateWindowMinimumState()
            observeWindowIfNeeded()
            coordinator?.applyLayout(in: self)
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            coordinator?.applyLayout(in: self)
        }

        override func adjustSubviews() {
            coordinator?.applyLayout(in: self)
        }

        private func updateWindowMinimumState() {
            guard browserIsActive,
                  let window = window as? StreamPresentationWindow else { return }
            let minimum = HostBrowserLayout.minimumContentSize(
                dividerThickness: dividerThickness)
            window.setLiveResizeMinimumContentSize(minimum)
            if window.contentMinSize.width >= minimum.width,
               window.contentMinSize.height >= minimum.height {
                window.enforcesLiveResizeMinimum = true
            }
        }

        /// Undoes macOS's per-display-arrangement window resize when a monitor
        /// is connected, disconnected, or woken while the browser is up.
        private func observeWindowIfNeeded() {
            guard observedWindow !== window else { return }
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
            observedWindow = window
            guard let window else { return }

            displayArrangement = Self.currentDisplayArrangement()
            let center = NotificationCenter.default
            windowObservers.append(center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    let arrangement = Self.currentDisplayArrangement()
                    guard arrangement != self.displayArrangement else { return }
                    self.displayArrangement = arrangement
                    self.displaysChangedAt = ProcessInfo.processInfo.systemUptime
                    self.keepBrowserFrameAfterDisplayChange(on: window)
                }
            })
            windowObservers.append(center.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.keepBrowserFrameAfterDisplayChange(on: window)
                }
            })
        }

        private func keepBrowserFrameAfterDisplayChange(on window: NSWindow) {
            guard browserIsActive,
                  !isRestoringDisplayChangeFrame,
                  !window.inLiveResize,
                  !StreamFullscreenMode.isActive(window),
                  !window.styleMask.contains(.fullScreen),
                  let changedAt = displaysChangedAt,
                  ProcessInfo.processInfo.systemUptime - changedAt < Self.displayChangeWindow,
                  let screen = window.screen ?? NSScreen.main else { return }
            let expected = HostBrowserLayout.launchFrame(for: window, on: screen)
            guard window.frame.size != expected.size else { return }
            isRestoringDisplayChangeFrame = true
            window.setFrame(expected, display: true)
            HostBrowserLayout.enforceMinimumContentSize(
                on: window, dividerThickness: dividerThickness)
            isRestoringDisplayChangeFrame = false
        }

        private static func currentDisplayArrangement() -> String {
            NSScreen.screens
                .map { "\($0.displayID)@\(NSStringFromRect($0.frame))" }
                .joined(separator: "|")
        }
    }

    /// Top-left origin, so a host taller than its pane stays put at the top
    /// and loses its bottom edge, whatever height the pane has.
    @MainActor
    final class HostListPane: NSView {
        override var isFlipped: Bool { true }
    }

    @MainActor
    final class HostDetailSurface: NSVisualEffectView {
        override var isFlipped: Bool { true }
    }

    @MainActor
    final class Coordinator: NSObject, NSSplitViewDelegate {
        private var model: AppModel
        weak var splitView: HostSplitView?
        let hostListPane = HostListPane()
        let hostList: NSHostingView<HostSidebar>
        let hostDetail: NSHostingView<HostDetailView>
        let hostDetailSurface = HostDetailSurface()
        var browserIsActive = true
        private var sidebarWidth: CGFloat = HostBrowserLayout.preferredHostListWidth

        init(model: AppModel) {
            self.model = model
            hostList = NSHostingView(rootView: HostSidebar(model: model))
            hostDetail = NSHostingView(rootView: HostDetailView(model: model))
            super.init()
            observeResizeEnd()

            // The split view owns both panes' size. Letting either hosting view
            // publish its SwiftUI ideal size made the first layout widen an
            // explicitly 800-point window back to roughly 1100 points.
            hostList.sizingOptions = []
            hostDetail.sizingOptions = []

            // This is the pane's background, not a SwiftUI color laid over the
            // window. Behind-window blending samples the desktop beneath
            // Serval, and the sidebar material gives both sides of the split
            // view the same native macOS translucency.
            hostDetailSurface.material = .sidebar
            hostDetailSurface.blendingMode = .behindWindow
            hostDetailSurface.state = .followsWindowActiveState
            hostListPane.addSubview(hostList)
            hostDetailSurface.addSubview(hostDetail)

            // NSHostingView does not clip by default. These boundaries keep a
            // hosted SwiftUI minimum from ever painting across the divider or
            // beyond the split view while a frame is being restored.
            hostList.clipsToBounds = true
            hostDetail.clipsToBounds = true
            hostListPane.clipsToBounds = true
            hostDetailSurface.clipsToBounds = true
        }

        private func observeResizeEnd() {
            model.onBrowserResizeEnded = { [weak self] in
                guard let self, let splitView = self.splitView else { return }
                self.applyLayout(in: splitView)
            }
        }

        func update(model: AppModel) {
            guard self.model !== model else { return }
            self.model = model
            observeResizeEnd()
            hostList.rootView = HostSidebar(model: model)
            hostDetail.rootView = HostDetailView(model: model)
        }

        func resetSidebarWidth(in splitView: NSSplitView) {
            sidebarWidth = HostBrowserLayout.preferredHostListWidth
            applyLayout(in: splitView)
        }

        private func clampedSidebarWidth(for totalWidth: CGFloat,
                                         dividerThickness: CGFloat,
                                         preferred: CGFloat) -> CGFloat {
            let maximumLeavingDetailVisible = totalWidth
                - dividerThickness
                - HostBrowserLayout.minimumDetailWidth
            let legalMaximum = min(
                HostBrowserLayout.maximumHostListWidth,
                max(HostBrowserLayout.minimumHostListWidth,
                    maximumLeavingDetailVisible))
            return min(
                max(preferred, HostBrowserLayout.minimumHostListWidth),
                legalMaximum
            ).rounded()
        }

        func applyLayout(in splitView: NSSplitView) {
            let bounds = splitView.bounds
            guard bounds.width > 0, bounds.height > 0,
                  splitView.arrangedSubviews.count == 2 else { return }
            let divider = splitView.dividerThickness
            let leftWidth = clampedSidebarWidth(
                for: bounds.width,
                dividerThickness: divider,
                preferred: sidebarWidth)
            let rightX = leftWidth + divider
            let rightWidth = max(0, bounds.width - rightX)
            let leftFrame = NSRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
            let rightFrame = NSRect(x: rightX, y: 0, width: rightWidth, height: bounds.height)
            if hostListPane.frame != leftFrame {
                hostListPane.frame = leftFrame
            }
            if hostDetailSurface.frame != rightFrame {
                hostDetailSurface.frame = rightFrame
            }
            let hosts = hostFrames(listPane: leftFrame.size, detailPane: rightFrame.size,
                                   divider: divider,
                                   tallest: splitView.window?.screen?.frame.height ?? 0)
            if hostList.frame != hosts.list {
                hostList.frame = hosts.list
            }
            if hostDetail.frame != hosts.detail {
                hostDetail.frame = hosts.detail
            }
        }

        /// Where the two SwiftUI hosts go inside their panes.
        ///
        /// At rest, and while someone drags the window's edge, each fills its
        /// pane. Under a stream they keep their width, and the first time the
        /// window outgrows them they take the display's height in one go. On
        /// the way back the page already has its final width, centered in a
        /// pane that is still closing in, and only its position changes.
        private func hostFrames(listPane: NSSize, detailPane: NSSize, divider: CGFloat,
                                tallest: CGFloat) -> (list: NSRect, detail: NSRect) {
            let filled = (list: NSRect(origin: .zero, size: listPane),
                          detail: NSRect(origin: .zero, size: detailPane))
            guard hostDetail.frame.width > 0, hostList.frame.width > 0 else { return filled }

            if !browserIsActive {
                let height = detailPane.height > hostDetail.frame.height
                    ? max(detailPane.height, tallest) : hostDetail.frame.height
                return (NSRect(x: 0, y: 0, width: hostList.frame.width, height: height),
                        NSRect(x: 0, y: 0, width: hostDetail.frame.width, height: height))
            }
            if let target = model.browserResizeTargetWidth {
                let width = target - listPane.width - divider
                let height = max(detailPane.height, hostDetail.frame.height)
                return (NSRect(x: 0, y: 0, width: listPane.width, height: height),
                        NSRect(x: ((detailPane.width - width) / 2).rounded(), y: 0,
                               width: width, height: height))
            }
            return filled
        }

        func splitView(_ splitView: NSSplitView,
                       resizeSubviewsWithOldSize oldSize: NSSize) {
            applyLayout(in: splitView)
        }

        /// Dragging the divider sets the panes' frames & calls nothing else here,
        /// so without this the two hosts keep their old widths: a gap beside a
        /// widened list & a page pushed past the window's right edge.
        func splitViewDidResizeSubviews(_ notification: Notification) {
            guard let splitView else { return }
            applyLayout(in: splitView)
        }

        func splitView(_ splitView: NSSplitView,
                       canCollapseSubview subview: NSView) -> Bool {
            false
        }

        func splitView(_ splitView: NSSplitView,
                       shouldCollapseSubview subview: NSView,
                       forDoubleClickOnDividerAt dividerIndex: Int) -> Bool {
            false
        }

        func splitView(_ splitView: NSSplitView,
                       constrainMinCoordinate proposedMinimumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            max(proposedMinimumPosition, HostBrowserLayout.minimumHostListWidth)
        }

        func splitView(_ splitView: NSSplitView,
                       constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            let legalMaximum = clampedSidebarWidth(
                for: splitView.bounds.width,
                dividerThickness: splitView.dividerThickness,
                preferred: HostBrowserLayout.maximumHostListWidth)
            return min(proposedMaximumPosition, legalMaximum)
        }

        func splitView(_ splitView: NSSplitView,
                       constrainSplitPosition proposedPosition: CGFloat,
                       ofSubviewAt dividerIndex: Int) -> CGFloat {
            let clamped = clampedSidebarWidth(
                for: splitView.bounds.width,
                dividerThickness: splitView.dividerThickness,
                preferred: proposedPosition)
            if browserIsActive {
                sidebarWidth = clamped
            }
            return clamped
        }
    }
}

/// Tells the model whether the browser window is visible on screen so
/// discovery and host polling pause when minimized, covered, or streaming.
private struct BrowserVisibilityReporter: NSViewRepresentable {
    let suppressed: Bool
    let rememberWindow: (NSWindow) -> Void
    let report: (Bool) -> Void

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(view: view, suppressed: suppressed,
                                   rememberWindow: rememberWindow, report: report)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.endObservation()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private var observers: [any NSObjectProtocol] = []
        private weak var window: NSWindow?
        private var suppressed = false
        private var rememberWindow: ((NSWindow) -> Void)?
        private var report: ((Bool) -> Void)?
        private var lastPublishedVisibility: Bool?
        private var pendingPublish: DispatchWorkItem?

        func update(view: NSView, suppressed: Bool,
                    rememberWindow: @escaping (NSWindow) -> Void,
                    report: @escaping (Bool) -> Void) {
            self.suppressed = suppressed
            self.rememberWindow = rememberWindow
            self.report = report
            if bind(to: view) {
                schedulePublish()
            } else {
                DispatchQueue.main.async { [weak self, weak view] in
                    guard let self, self.report != nil,
                          let view, self.bind(to: view) else { return }
                    self.schedulePublish()
                }
            }
        }

        /// Full teardown: stop listening and forget the window.
        func endObservation() {
            pendingPublish?.cancel()
            pendingPublish = nil
            removeObservers()
            window = nil
            rememberWindow = nil
            report = nil
            lastPublishedVisibility = nil
        }

        private func removeObservers() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
        }

        private func bind(to view: NSView) -> Bool {
            guard let found = view.window else { return false }
            if found !== window {
                window = found
                observe()
            }
            rememberWindow?(found)
            return true
        }

        private func observe() {
            removeObservers()
            let center = NotificationCenter.default
            for name: Notification.Name in [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSApplication.didBecomeActiveNotification
            ] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.schedulePublish() }
                })
            }
        }

        private func schedulePublish() {
            guard pendingPublish == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingPublish = nil
                self.publish()
            }
            pendingPublish = work
            DispatchQueue.main.async(execute: work)
        }

        private func publish() {
            let current = isVisible
            guard current != lastPublishedVisibility else { return }
            lastPublishedVisibility = current
            report?(current)
        }

        private var isVisible: Bool {
            guard !suppressed, let window, !window.isMiniaturized else {
                return false
            }
            return window.occlusionState.contains(.visible)
        }
    }
}

#Preview {
    ContentView(model: AppModel())
        .environment(StreamPreferences.shared)
}

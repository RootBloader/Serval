import AppKit
import MoonlightCore
import SwiftUI

/// The Settings scene, reached with Command-comma like every other Mac app.
struct SettingsView: View {
    @Bindable var preferences: StreamPreferences
    @Bindable var inputPreferences: InputPreferences
    var model: AppModel

    @Bindable private var navigation = SettingsNavigation.shared
    @State private var selectedTab: SettingsTab = .video
    @State private var hasVisitedHostSetup = false

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return short.isEmpty ? "Serval" : "Serval \(short)"
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 192)
                .background {
                    SettingsVisualEffectSurface(material: .sidebar,
                                                blendingMode: .behindWindow)
                        .ignoresSafeArea()
                }

            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
                .ignoresSafeArea()

            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    Color(nsColor: .windowBackgroundColor)
                        .ignoresSafeArea()
                }
        }
        .frame(width: 860, height: 590)
        .preferredColorScheme(.dark)
        .background(SettingsWindowRegistration())
        .onAppear {
            consumeRequestedTab()
            if selectedTab == .hostSetup {
                hasVisitedHostSetup = true
            }
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .hostSetup {
                hasVisitedHostSetup = true
            }
        }
        .onChange(of: navigation.requestedTab) {
            consumeRequestedTab()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Settings")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)
                .padding(.bottom, 4)

            ForEach(SettingsTab.allCases, id: \.self) { tab in
                SettingsSidebarRow(tab: tab, isSelected: selectedTab == tab) {
                    selectedTab = tab
                }
            }

            Spacer()

            Text(appVersion)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)
        }
        .padding(.top, 46)
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: selectedTab.symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(selectedTab.title)
                        .font(.system(size: 15, weight: .semibold))
                    Text(selectedTab.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if selectedTab == .hostSetup, let host = model.selectedHost {
                    HStack(spacing: 6) {
                        Image(systemName: "pc")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(host.name)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.06), in: Capsule())
                }
            }
            .padding(.horizontal, 36)
            .frame(height: 54)

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)

            ZStack {
                switch selectedTab {
                case .video:
                    VideoSettings(preferences: preferences, streamActive: model.activeStream != nil)
                        .settingsPageMargins()
                case .controls:
                    ControlsSettings(preferences: inputPreferences, model: model)
                        .settingsPageMargins()
                case .extensions:
                    ExtensionsSettings(input: inputPreferences)
                        .settingsPageMargins()
                case .hostSetup:
                    EmptyView()
                case .acknowledgements:
                    Acknowledgements()
                        .settingsPageMargins()
                }

                if hasVisitedHostSetup {
                    HostSetupSettings(model: model)
                        .settingsPageMargins()
                        .opacity(selectedTab == .hostSetup ? 1 : 0)
                        .allowsHitTesting(selectedTab == .hostSetup)
                        .accessibilityHidden(selectedTab != .hostSetup)
                        .zIndex(selectedTab == .hostSetup ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// A request survives until a Settings window is there to honor it, so
    /// setting it before the window exists and setting it while the window is
    /// already open both land on the same tab.
    private func consumeRequestedTab() {
        guard let requested = navigation.requestedTab else { return }
        selectedTab = requested
        navigation.requestedTab = nil
    }
}

enum SettingsTab: CaseIterable, Hashable {
    case video, controls, extensions, hostSetup, acknowledgements

    var title: String {
        switch self {
        case .video: "Stream"
        case .controls: "Controls"
        case .extensions: "Extensions"
        case .hostSetup: "Host setup"
        case .acknowledgements: "Licenses"
        }
    }

    var symbol: String {
        switch self {
        case .video: "rectangle.on.rectangle"
        case .controls: "keyboard"
        case .extensions: "puzzlepiece.extension"
        case .hostSetup: "pc"
        case .acknowledgements: "doc.text"
        }
    }

    var subtitle: String {
        switch self {
        case .video: "Resolution, frame rate, color, and audio"
        case .controls: "Shortcuts, pointer, and controllers"
        case .extensions: "Optional macOS helpers"
        case .hostSetup: "Remote PC settings over paired channel"
        case .acknowledgements: "Acknowledgements and source code"
        }
    }
}

private struct SettingsSidebarRow: View {
    let tab: SettingsTab
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(isSelected ? Color.accentColor.opacity(0.20) : Color.white.opacity(0.06))
                    )
                    .accessibilityHidden(true)

                Text(tab.title)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected
                          ? Color.accentColor.opacity(0.14)
                          : (isHovered ? Color.white.opacity(0.06) : Color.clear))
            }
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor.opacity(0.28), lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct SettingsVisualEffectSurface: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = .followsWindowActiveState
    }
}

/// The one place a view outside the Settings window can ask it to open on a
/// specific tab. `openSettings()` alone always shows the last-used tab; the
/// extensions-offline badge needs Extensions specifically.
@MainActor
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var requestedTab: SettingsTab?
}

private extension View {
    /// Insets the rows inside each page's scroll view without moving its
    /// scrollbar away from the window edge.
    ///
    /// The trailing margin gives back only what the scroller actually takes
    /// from the content. A legacy scroller sits in the layout and narrows the
    /// content by its own width, so the margin is reduced to match and the two
    /// sides still look equal. An overlay scroller floats above the content and
    /// takes nothing, so subtracting its width there was subtracting fifteen
    /// points that were never spent: every page ran 36 points from the left
    /// edge and 21 from the right.
    func settingsPageMargins() -> some View {
        let sideMargin: CGFloat = 36
        let scrollerWidth = NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            : 0
        return contentMargins(.leading, sideMargin, for: .scrollContent)
            .contentMargins(.trailing, max(0, sideMargin - scrollerWidth),
                            for: .scrollContent)
    }
}

/// The exact Settings window, kept weakly so fullscreen entry can close it
/// without guessing from titles, window classes, or whichever window happens
/// to be key. SwiftUI owns its lifetime and this registry owns none of it.
@MainActor
enum SettingsWindowRegistry {
    private static weak var window: NSWindow?

    static func register(_ candidate: NSWindow) {
        window = candidate
        // A fullscreen stream on a multi-display Mac hides the menu bar by
        // covering it, which puts the stream above every ordinary window.
        // Settings opened during that stream has to be told where to sit or it
        // opens behind the picture, invisible, with the app looking wedged.
        candidate.level = StreamFullscreenMode.companionWindowLevel
    }

    static func unregister(_ candidate: NSWindow?) {
        guard window === candidate else { return }
        window = nil
    }

    static func close() {
        window?.performClose(nil)
    }

    /// Closes Settings along with the window it was opened from.
    ///
    /// SwiftUI keeps the Settings scene alive on its own, so closing the main
    /// window used to leave Settings on screen: AppKit still counted a visible
    /// window and never asked about terminating, the browser was gone, and
    /// nothing left on screen could bring it back. `close()` rather than
    /// `performClose(nil)`, because AppKit's last-window-closed check runs on
    /// the same turn the main window closes and a deferred close leaves a
    /// visible window for it to find.
    static func closeWithMainWindow() {
        visibleWindow()?.close()
    }

    /// The Settings window while it is on screen. Fullscreen entry closes it,
    /// but the menu item still works during a stream, so returning to Serval
    /// has to know whether there is a window to come back underneath.
    static func visibleWindow() -> NSWindow? {
        guard let window, window.isVisible else { return nil }
        return window
    }
}

private struct SettingsWindowRegistration: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.collectionBehavior.remove(.fullScreenPrimary)
            window.collectionBehavior.remove(.fullScreenAuxiliary)
            window.collectionBehavior.insert(.fullScreenNone)
            window.tabbingMode = .disallowed
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.titleVisibility = .hidden
            window.toolbar = nil
            window.isOpaque = false
            window.backgroundColor = .windowBackgroundColor
            coordinator.window = window
            SettingsWindowRegistry.register(window)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        SettingsWindowRegistry.unregister(coordinator.window)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var window: NSWindow?
    }
}

/// A section footer, which every tab uses and none of them should be styling
/// itself.
struct SettingsFooter: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

import MoonlightCore
import SwiftUI

/// The host list. Every host shows what state it is in without being selected:
/// ready, not paired, offline, or still being checked.
///
/// Three sections, because there are three kinds of row. Hosts is what this Mac
/// keeps: paired machines and anything added by address, saved to disk and
/// there until removed. Discoverable is what is on the network & answering
/// right now, with nothing saved for it; pairing with one moves it up, & a
/// machine that goes to sleep or leaves goes off the list. Not answering is a
/// machine that advertises Caracal & has never replied, which would otherwise
/// look like an app that can't see the host. Selecting it says what to check.
struct HostSidebar: View {
    @Bindable var model: AppModel
    @FocusState private var listIsFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The statuses on screen. A change inside a list's row fades only when the
    /// animation starts outside the list; `.animation` in the row does nothing.
    @State private var shownStatuses: [HostRecord.ID: ConnectionStatus] = [:]

    private var statuses: [HostRecord.ID: ConnectionStatus] {
        Dictionary(model.allHosts.map { ($0.id, model.displayStatus(for: $0)) },
                   uniquingKeysWith: { first, _ in first })
    }

    private func shownStatus(of host: HostRecord) -> ConnectionStatus {
        shownStatuses[host.id] ?? model.displayStatus(for: host)
    }

    /// Which rows there are and where. Rows fade & slide when this changes, and
    /// at no other time.
    private var rowOrder: [[HostRecord.ID]] {
        [model.hosts, model.discoverable, model.unanswered].map { $0.map(\.id) }
    }

    /// macOS fills the selected row with gold only while the list has the
    /// keyboard in the key window, & with gray otherwise. A sidebar list
    /// leaves `backgroundProminence` at standard, so the rows are told here.
    private func isOnGold(_ host: HostRecord) -> Bool {
        host.id == model.selectedHostID && listIsFocused && controlActiveState == .key
    }

    var body: some View {
        // The saved list loads a moment after the window opens. Starting the
        // list with it keeps its rows from sliding in at every launch.
        if model.hasLoadedHosts {
            hostList
        } else {
            Color.clear
        }
    }

    private var hostList: some View {
        List(selection: $model.selectedHostID) {
                if !model.hosts.isEmpty {
                    Section("Hosts") {
                        ForEach(model.hosts) { host in
                            HostRow(host: host, status: shownStatus(of: host),
                                    isOnGold: isOnGold(host))
                                .tag(host.id)
                                .contextMenu {
                                    if model.canWake(host) {
                                        Button("Wake") {
                                            Task { await model.wake(host) }
                                        }
                                    }
                                    Button("Remove", role: .destructive) {
                                        Task { await model.remove(host) }
                                    }
                                }
                        }
                    }
                }

                if !model.discoverable.isEmpty {
                    Section("Discoverable") {
                        ForEach(model.discoverable) { host in
                            HostRow(host: host, status: shownStatus(of: host),
                                    kind: .discoverable, isOnGold: isOnGold(host))
                                .tag(host.id)
                                .contextMenu {
                                    Button("Pair") {
                                        model.startPairing(with: host)
                                    }
                                }
                        }
                    }
                }
                if !model.unanswered.isEmpty {
                    Section("Not answering") {
                        ForEach(model.unanswered) { host in
                            HostRow(host: host, status: shownStatus(of: host),
                                    kind: .unanswered, isOnGold: isOnGold(host))
                                .tag(host.id)
                                .contextMenu {
                                    Button("Hide Until It Answers") {
                                        model.hideUntilItAnswers(host)
                                    }
                                }
                        }
                    }
                }
        }
        .listStyle(.sidebar)
        .focused($listIsFocused)
        .overlay {
            if model.allHosts.isEmpty {
                Text(model.isLocalNetworkBlocked ? "Local network access is off" : "Looking for hosts")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
        .animation(HostListMotion.animation(reduceMotion: reduceMotion), value: rowOrder)
        .onChange(of: statuses, initial: true) { _, new in
            withAnimation(HostListMotion.animation(reduceMotion: reduceMotion)) {
                shownStatuses = new
            }
        }
    }
}

/// How the host list & the page beside it move when the network does.
enum HostListMotion {
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.25)
    }
}

extension View {
    /// Fades what changes about one host. Selecting another host is a click,
    /// and its page is there at once.
    func fadesHostChanges(_ value: some Equatable, of host: HostRecord.ID,
                          animation: Animation?) -> some View {
        transaction(value: host) { $0.animation = nil }
            .animation(animation, value: value)
    }
}

/// Fades between the status colors by stacking them. Blending the sidebar's
/// vibrant gray into a plain color flashes brighter than either.
private struct StatusDot: View {
    let color: Color

    var body: some View {
        ZStack {
            ForEach([Color.secondary, .servalReady, .servalWarning], id: \.self) { choice in
                Circle().fill(choice).opacity(choice == color ? 1 : 0)
            }
        }
    }
}

private struct HostRow: View {
    let host: HostRecord
    let status: ConnectionStatus
    enum Kind {
        case saved
        /// Every row under Discoverable is unpaired, so printing "Not paired"
        /// on each one says nothing and the warning dot warns about nothing.
        /// The address is the line worth reading there. A discovered host that
        /// has stopped answering still says so.
        case discoverable
        /// The section says it isn't answering, so its address is the news.
        case unanswered
    }
    var kind = Kind.saved

    /// Whether the list is filling this row with gold.
    var isOnGold = false

    private var subtitle: String {
        guard kind == .unanswered || (kind == .discoverable && status == .unpaired),
              let address = host.preferredAddress else { return status.shortLabel }
        return address
    }

    private var dotColor: Color {
        switch kind {
        case .unanswered: .servalWarning
        case .discoverable where status == .unpaired: .secondary
        case .discoverable, .saved: status.indicator.dotColor
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            StatusDot(color: dotColor)
                .frame(width: 8, height: 8)
                // The status colors are made for dark panels: green on gold is
                // 1.03 to 1. A dark disc under the dot keeps its color readable
                // on the selected row without moving the text.
                .background {
                    if isOnGold {
                        Circle().fill(.servalOnGold).padding(-3)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isOnGold ? Color.servalOnGold : .primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(isOnGold ? Color.servalOnGold.opacity(0.8) : .secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
        .padding(.vertical, 2)
    }
}

extension ConnectionStatus.Indicator {
    /// The status dot's color. Green for a host that can stream, coral for
    /// one that needs the user, and the secondary gray for everything not yet
    /// answering.
    var dotColor: Color {
        switch self {
        case .ready, .busy, .live: .servalReady
        case .warning, .error: .servalWarning
        case .offline, .idle, .connecting: .secondary
        }
    }
}

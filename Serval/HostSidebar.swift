import MoonlightCore
import SwiftUI

/// The host list. Every host shows what state it is in without being selected:
/// ready, not paired, offline, or still being checked.
///
/// Three sections, because there are three kinds of row. Hosts is what this Mac
/// keeps: paired machines and anything added by address, saved to disk and
/// there until removed. Discoverable is what Bonjour can see right now and
/// nothing has been saved for; pairing with one moves it up, and a machine
/// that stops advertising simply leaves. Not answering is the third state,
/// which used to render as nothing at all: a machine advertising Sunshine that
/// refuses every connection, which looks exactly like an app that cannot see
/// the host until the list says otherwise.
struct HostSidebar: View {
    @Bindable var model: AppModel
    @FocusState private var listIsFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    /// macOS fills the selected row with gold only while the list has the
    /// keyboard in the key window, & with gray otherwise. A sidebar list
    /// leaves `backgroundProminence` at standard, so the rows are told here.
    private func isOnGold(_ host: HostRecord) -> Bool {
        host.id == model.selectedHostID && listIsFocused && controlActiveState == .key
    }

    var body: some View {
        List(selection: $model.selectedHostID) {
                if !model.hosts.isEmpty {
                    Section("Hosts") {
                        ForEach(model.hosts) { host in
                            HostRow(host: host, status: model.connectionStatus(for: host),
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
                            HostRow(host: host, status: model.connectionStatus(for: host),
                                    isDiscoverable: true, isOnGold: isOnGold(host))
                                .tag(host.id)
                                .contextMenu {
                                    Button("Pair") {
                                        model.startPairing(with: host)
                                    }
                                }
                        }
                    }
                }
                if !model.unreachableAdvertisements.isEmpty {
                    Section("Not answering") {
                        ForEach(model.unreachableAdvertisements, id: \.name) { advertised in
                            UnreachableRow(name: advertised.name)
                        }
                    }
                }
        }
        .listStyle(.sidebar)
        .focused($listIsFocused)
        .overlay {
            // "Looking for hosts" over a list that is explaining why a
            // machine it can see is unreachable would contradict it.
            if model.allHosts.isEmpty, model.unreachableAdvertisements.isEmpty {
                Text("Looking for hosts")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A machine that is advertising Sunshine and refusing every connection.
///
/// Not a `HostRow`: there is nothing to select, no pairing to offer and no
/// address to put on the second line, because a connection that never opened
/// resolved none. What it has to say is why the machine is not in the list
/// above, and that is a sentence rather than a status label.
///
/// The advice names client isolation first because it is the case that hides
/// best: the advertisement arrives over multicast and looks completely healthy,
/// while every unicast packet to the host is dropped, so both the PC and
/// Serval appear to be working correctly.
private struct UnreachableRow: View {
    let name: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.servalWarning)
                .font(.caption)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text("Advertising, but refusing every connection. Check the router for client isolation (sometimes called AP isolation or guest mode), then the host's firewall.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct HostRow: View {
    let host: HostRecord
    let status: ConnectionStatus
    /// Every row under Discoverable is unpaired, so printing "Not paired" on
    /// each one says nothing and the warning dot warns about nothing. The
    /// address is the line worth reading there. A discovered host that has
    /// stopped answering still says so.
    var isDiscoverable = false

    /// Whether the list is filling this row with gold.
    var isOnGold = false

    private var subtitle: String {
        guard isDiscoverable, status == .unpaired,
              let address = host.preferredAddress else { return status.shortLabel }
        return address
    }

    private var dotColor: Color {
        isDiscoverable && status == .unpaired ? .secondary : status.indicator.dotColor
    }

    var body: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(dotColor)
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

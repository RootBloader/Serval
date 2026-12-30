import MoonlightCore
import Observation
import SwiftUI

/// The devices a Caracal host lets connect, read and changed over the paired
/// channel. The same list as the Paired Devices row in Caracal's own window:
/// devices paired with a PIN and through Jumpstart together, each one renamed
/// in place or removed.
@MainActor
@Observable
final class HostPairedDevices {
    private(set) var clients: [PairedClient] = []
    /// This Mac's certificate fingerprint, which picks its own entry out of
    /// the list.
    private(set) var ownFingerprint: String?
    private(set) var error: String?
    private(set) var hasLoaded = false
    /// Moves on every load, including one that changed nothing, so a row
    /// can put the host's name back after a rename the host refused.
    private(set) var generation = 0

    func load(client: NvHTTPClient, host: HostRecord) async {
        ownFingerprint = client.ownCertificateFingerprint()
        do {
            clients = try await client.pairedClients()
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = AppModel.describe(error, host: host)
        }
        hasLoaded = true
        generation += 1
    }

    func isThisMac(_ entry: PairedClient) -> Bool {
        ownFingerprint.map(entry.isClient(withFingerprint:)) ?? false
    }

    func rename(_ entry: PairedClient, to name: String,
                client: NvHTTPClient, host: HostRecord) async {
        do {
            try await client.renameClient(uuid: entry.uuid, name: name)
        } catch PairedClientError.refused(let reason) {
            error = reason
        } catch PairedClientError.unsupported {
            error = "\(host.name) runs a Caracal from before 2.4.0, which can't rename devices from here. Update Caracal on the PC, or rename it in Caracal's own window."
        } catch {
            self.error = AppModel.describe(error, host: host)
        }
        await reload(client: client, host: host)
    }

    func remove(_ entry: PairedClient, client: NvHTTPClient, host: HostRecord) async {
        do {
            try await client.unpairClient(uuid: entry.uuid)
        } catch PairedClientError.refused(let reason) {
            error = reason
        } catch {
            self.error = AppModel.describe(error, host: host)
        }
        await reload(client: client, host: host)
    }

    /// Re-reads the list after a change, keeping a refusal's message on
    /// screen rather than clearing it with the fresh list.
    private func reload(client: NvHTTPClient, host: HostRecord) async {
        let message = error
        await load(client: client, host: host)
        if error == nil { error = message }
    }
}

/// The Pairing section of the host tab: a count that opens the list, the way
/// Caracal's Pairing card does.
struct PairedDevicesSection: View {
    var model: AppModel
    let host: HostRecord
    @State private var devices = HostPairedDevices()
    @State private var expanded = false

    var body: some View {
        Section {
            if devices.clients.isEmpty {
                summary
            } else {
                // The same header the encoder sections in Advanced use: the
                // whole row is the button, not just the chevron. A
                // DisclosureGroup's own target was the arrow, which was hard
                // to hit.
                Button {
                    withAnimation { expanded.toggle() }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 12)
                            .accessibilityHidden(true)
                        summary
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityHint(expanded ? "Hides the paired devices" : "Shows the paired devices")

                if expanded {
                    ForEach(devices.clients) { entry in
                        PairedDeviceRow(entry: entry,
                                        isThisMac: devices.isThisMac(entry),
                                        hostName: host.name,
                                        listGeneration: devices.generation,
                                        rename: { name in
                                            Task {
                                                await devices.rename(entry, to: name,
                                                                     client: model.client(for: host),
                                                                     host: host)
                                            }
                                        },
                                        remove: {
                                            Task {
                                                await devices.remove(entry,
                                                                     client: model.client(for: host),
                                                                     host: host)
                                            }
                                        })
                    }
                }
            }
            if let error = devices.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.servalError)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Pairing")
        }
        .task(id: host.id) {
            await devices.load(client: model.client(for: host), host: host)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(countTitle)
                .font(.body.weight(.medium))
            Text(devices.clients.isEmpty && devices.hasLoaded
                 ? "No devices are paired with \(host.name)."
                 : "Rename or remove the devices that can connect to \(host.name).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var countTitle: String {
        guard devices.hasLoaded else { return "Paired Devices" }
        let count = devices.clients.count
        return count == 1 ? "1 Paired Device" : "\(count) Paired Devices"
    }
}

/// One device: its name, edited where it is shown, what the host knows about
/// it, and a cross that removes it after asking.
private struct PairedDeviceRow: View {
    let entry: PairedClient
    let isThisMac: Bool
    let hostName: String
    let listGeneration: Int
    let rename: (String) -> Void
    let remove: () -> Void

    @State private var draft = ""
    /// The name last sent, so Return and the focus loss after it send once.
    @State private var sentName: String?
    @State private var confirmingRemoval = false
    @FocusState private var editing: Bool

    /// Caracal refuses a longer name.
    private static let maxNameLength = 64

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                // No label: a grouped Form lays a labelled field out as a
                // title on the left and the text pushed to the right, and the
                // name is the row's title here.
                TextField("", text: $draft, prompt: Text("Name"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.leading)
                    .focused($editing)
                    // Return and leaving the field both save; `sentName`
                    // keeps the second from sending the same name again.
                    .onSubmit {
                        commit()
                        editing = false
                    }
                    .onExitCommand {
                        draft = entry.name
                        editing = false
                    }
                    .onChange(of: draft) { _, new in
                        if new.count > Self.maxNameLength {
                            draft = String(new.prefix(Self.maxNameLength))
                        }
                    }
                    .onChange(of: editing) { _, now in
                        if !now { commit() }
                    }
                    .help("Click to rename")
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button {
                confirmingRemoval = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isThisMac)
            .help(isThisMac
                  ? "To unpair this Mac, remove \(hostName) from Serval's host list."
                  : "Remove \(entry.name)")
            .accessibilityLabel("Remove \(entry.name)")
        }
        .onAppear { draft = entry.name }
        // Every reload, whether or not the name changed: a refused rename
        // leaves the host's name as it was, and the field goes back to it.
        .onChange(of: listGeneration) {
            sentName = nil
            if !editing { draft = entry.name }
        }
        .confirmationDialog("Remove \(entry.name)?", isPresented: $confirmingRemoval) {
            Button("Remove", role: .destructive, action: remove)
        } message: {
            Text("It stops connecting to \(hostName) straight away. To use it with \(hostName) again, pair it again.")
        }
    }

    /// A changed, non-empty name goes to the host. An emptied one is taken as
    /// a change of mind, the same as Caracal's own list.
    private func commit() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != entry.name else {
            draft = entry.name
            return
        }
        guard name != sentName else { return }
        sentName = name
        rename(name)
    }

    private var detail: String {
        var parts: [String] = []
        if isThisMac { parts.append("This Mac") }
        if !entry.enabled { parts.append("Turned off") }
        if let pairedAt = entry.pairedAt {
            parts.append("Paired " + pairedAt.formatted(.dateTime.day().month(.abbreviated).year()))
        }
        if entry.fingerprint.count >= 12 {
            parts.append(entry.fingerprint.prefix(12).uppercased())
        }
        return parts.isEmpty ? "Paired" : parts.joined(separator: " · ")
    }
}

import Foundation

/// Pairing status of a known host.
public enum PairState: String, Codable, Sendable, Hashable {
    case unpaired
    case paired
}

/// One game host this client knows about, whether it arrived over Bonjour or
/// through the manual-add field. Persisted as JSON by `HostStore`.
public struct HostRecord: Codable, Sendable, Hashable, Identifiable {
    /// Client-side identity. Stable across renames and address changes; never
    /// derived from anything the host reports.
    public var id: UUID

    /// Display name shown in the host list.
    public var name: String

    /// What the host last called itself. Tells a name that came from the host,
    /// which follows a rename, from one the user chose, which doesn't.
    public var reportedName: String?

    /// The host's own uuid from its serverinfo response. Nil until first
    /// contact; once set it is the strongest dedup key `HostStore.merge` has,
    /// and the only one that survives a machine changing every address it has.
    public var hostUUID: String?

    /// Every address this machine is known by.
    public var addresses: HostAddresses

    /// Caracal's fixed TLS API port. This is computed rather than stored so an
    /// old record cannot restore the removed configurable-port architecture.
    public var port: UInt16 { CaracalProtocol.apiPort }

    /// Whether this client has completed pairing with the host.
    public var pairState: PairState

    /// The SF Symbol chosen for this host in the browser. Nil follows the
    /// pairing state: a normal PC when paired and a closed display lock when
    /// unpaired. The app owns the symbol allowlist; Core only persists the
    /// user's choice with the rest of the host.
    public var iconSymbolName: String?

    /// DER-encoded server certificate pinned at pairing time.
    public var pinnedServerCertDER: Data?

    /// True when the user typed this host in by hand. Discovery may fill blank
    /// fields on a manual record but never overwrites its name.
    public var manuallyAdded: Bool

    /// Whether to ask this host for 4:4:4 chroma. A per-host opt-in, off by
    /// default and never turned on automatically: 4:4:4 is the largest lever for
    /// text and desktop clarity but costs bandwidth and host encode time, and
    /// only some hosts advertise it. Lives on the record so it survives across
    /// launches and travels with the host the same way its pairing does.
    public var prefersYUV444: Bool

    /// The host's hardware MAC address, canonicalized as "AA:BB:CC:DD:EE:FF", or
    /// nil until one has been captured after the host answered. It is what a
    /// Wake-on-LAN magic packet is addressed to, and the one field that still
    /// means something once the machine is asleep and every IP address it had
    /// has gone quiet. Read from serverinfo's `mac` first, with the kernel ARP
    /// cache as the fallback; see `WakeOnLAN`.
    public var mac: String?

    public init(
        id: UUID = UUID(),
        name: String,
        hostUUID: String? = nil,
        addresses: HostAddresses = HostAddresses(),
        port: UInt16 = CaracalProtocol.apiPort,
        pairState: PairState = .unpaired,
        pinnedServerCertDER: Data? = nil,
        manuallyAdded: Bool = false,
        prefersYUV444: Bool = false,
        mac: String? = nil,
        iconSymbolName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.hostUUID = hostUUID
        self.addresses = addresses
        // `port` is accepted only to migrate source and stored fixtures. The
        // protocol value is computed by `port` above.
        _ = port
        self.pairState = pairState
        self.pinnedServerCertDER = pinnedServerCertDER
        self.manuallyAdded = manuallyAdded
        self.prefersYUV444 = prefersYUV444
        self.mac = mac
        self.iconSymbolName = iconSymbolName
    }

    /// The address a request should go to, or nil when the record has none.
    public var preferredAddress: String? {
        addresses.candidates.first
    }
}

extension HostRecord {
    private enum CodingKeys: String, CodingKey {
        case id, name, hostUUID, addresses, pairState, pinnedServerCertDER, manuallyAdded
        case prefersYUV444
        case mac
        case reportedName
        case iconSymbolName
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(hostUUID, forKey: .hostUUID)
        try container.encode(addresses, forKey: .addresses)
        try container.encode(pairState, forKey: .pairState)
        try container.encodeIfPresent(pinnedServerCertDER, forKey: .pinnedServerCertDER)
        try container.encode(manuallyAdded, forKey: .manuallyAdded)
        try container.encode(prefersYUV444, forKey: .prefersYUV444)
        try container.encodeIfPresent(mac, forKey: .mac)
        try container.encodeIfPresent(reportedName, forKey: .reportedName)
        try container.encodeIfPresent(iconSymbolName, forKey: .iconSymbolName)
    }

    /// Optional fields fall back to their defaults, so one missing key does not
    /// cost a host its pairing and pinned certificate.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        hostUUID = try container.decodeIfPresent(String.self, forKey: .hostUUID)
        pairState = try container.decode(PairState.self, forKey: .pairState)
        pinnedServerCertDER = try container.decodeIfPresent(Data.self, forKey: .pinnedServerCertDER)
        manuallyAdded = try container.decode(Bool.self, forKey: .manuallyAdded)
        // Absent in records written by older builds; those default to off.
        prefersYUV444 = try container.decodeIfPresent(Bool.self, forKey: .prefersYUV444) ?? false
        // Absent until a host's MAC has been captured, and in every record
        // written before wake-on-LAN shipped.
        mac = try container.decodeIfPresent(String.self, forKey: .mac)
        reportedName = try container.decodeIfPresent(String.self, forKey: .reportedName)
        // Absent until hosts could have their own icon. Nil keeps the icon
        // tied to the current paired/unpaired state.
        iconSymbolName = try container.decodeIfPresent(String.self, forKey: .iconSymbolName)

        addresses = try container.decodeIfPresent(HostAddresses.self, forKey: .addresses) ?? HostAddresses()
    }
}

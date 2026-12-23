import Foundation

/// Parsed `/serverinfo` response. Only the fields Serval uses are surfaced;
/// hosts that omit an optional field decode with defaults.
public struct ServerInfo: Sendable, Hashable {
    /// Caracal wire-protocol version. Missing on Sunshine and GFE.
    public var caracalProtocolVersion: Int?

    /// Host state string, e.g. "SUNSHINE_SERVER_FREE" or
    /// "MJOLNIR_STATE_SERVER_AVAILABLE" (GFE).
    public var state: String?

    /// GameStream protocol version ("appversion"), e.g. "7.1.431.0".
    public var appVersion: String

    /// GFE release string; Sunshine reports the version it impersonates.
    public var gfeVersion: String?

    /// 1 when the host considers this client paired, 0 otherwise.
    public var pairStatus: Int

    /// Whether the host has a desktop stream session to resume or cancel.
    public var sessionActive: Bool

    /// Codec support bitmask (H.264/HEVC/AV1 and 10-bit variants).
    public var serverCodecModeSupport: Int

    /// LAN address the host reports for itself (`LocalIP`).
    public var localIP: String?

    /// Address the host is reachable at from outside the LAN (`ExternalIP`).
    public var externalIP: String?

    /// The MAC of the host's primary adapter (`mac`), as the host reports it in
    /// serverinfo. The wake-on-LAN target; see `WakeOnLAN`. May be all-zero when
    /// the host could not read its own adapter, which `WakeOnLAN.reportedMAC`
    /// treats as absent so capture falls back to the ARP table.
    public var mac: String?

    /// The host's own name, reported as `<hostname>` in serverinfo. The display
    /// label a host added by IP should adopt in place of its address.
    ///
    /// Lowercase, unlike the `LocalIP` and `ExternalIP` beside it. `child(_:)`
    /// matches exactly, so reading it as `Hostname` would always give nil and
    /// no host added by IP would ever be relabelled. A Vibeshine
    /// 1.16.0-stable.3 host sends `<hostname>GAMING-PC</hostname>`, and
    /// moonlight-qt reads the same lowercase key for GFE hosts.
    public var hostname: String?

    /// The host's own `uniqueid`, stable across address and port changes.
    /// `HostStore.merge` prefers it over address matching, which is the only
    /// way a host that moved to a new DHCP lease is recognized as the same
    /// machine instead of appearing twice.
    public var uniqueID: String?

    public init(state: String?, appVersion: String, gfeVersion: String?,
                pairStatus: Int, sessionActive: Bool = false, serverCodecModeSupport: Int,
                uniqueID: String? = nil, localIP: String? = nil, externalIP: String? = nil,
                mac: String? = nil, hostname: String? = nil,
                caracalProtocolVersion: Int? = nil) {
        self.caracalProtocolVersion = caracalProtocolVersion
        self.state = state
        self.appVersion = appVersion
        self.gfeVersion = gfeVersion
        self.pairStatus = pairStatus
        self.sessionActive = sessionActive
        self.serverCodecModeSupport = serverCodecModeSupport
        self.uniqueID = uniqueID
        self.localIP = localIP
        self.externalIP = externalIP
        self.mac = mac
        self.hostname = hostname
    }
}

/// Raw `/pair` response. The pairing engine interprets status and fields
/// itself, so non-200 codes surface here instead of throwing.
public struct NvPairResponse: Sendable, Hashable {
    /// Root `status_code` attribute.
    public var statusCode: Int

    /// Root `status_message` attribute, when the host sent a non-empty one.
    public var statusMessage: String?

    /// Child element name to text. Hex values (plaincert, challenge
    /// responses) stay as the hex strings the host sent.
    public var fields: [String: String]

    public init(statusCode: Int, statusMessage: String?, fields: [String: String]) {
        self.statusCode = statusCode
        self.statusMessage = statusMessage
        self.fields = fields
    }
}

extension ServerInfo {
    static func decode(_ data: Data) throws -> ServerInfo {
        let root = try NvXMLElement.validatedResponseRoot(data)
        guard let appVersion = root.child("appversion"), !appVersion.isEmpty else {
            throw NvHTTPError.malformedResponse
        }
        return ServerInfo(
            state: root.child("state"),
            appVersion: appVersion,
            gfeVersion: root.child("GfeVersion"),
            pairStatus: root.child("PairStatus").flatMap(Int.init) ?? 0,
            sessionActive: root.child("SessionActive") == "1",
            serverCodecModeSupport: root.child("ServerCodecModeSupport").flatMap(Int.init) ?? 0,
            uniqueID: root.child("uniqueid"),
            localIP: root.child("LocalIP"),
            externalIP: root.child("ExternalIP"),
            mac: root.child("mac"),
            hostname: root.child("hostname"),
            caracalProtocolVersion: root.child("CaracalProtocol").flatMap(Int.init)
        )
    }
}

extension NvPairResponse {
    static func decode(_ data: Data) throws -> NvPairResponse {
        let root = try NvXMLElement.parse(data)
        guard let code = root.statusCode else {
            throw NvHTTPError.malformedResponse
        }
        return NvPairResponse(statusCode: code, statusMessage: root.statusMessage,
                              fields: root.leafFields)
    }
}

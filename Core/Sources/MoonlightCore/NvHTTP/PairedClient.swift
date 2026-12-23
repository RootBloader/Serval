import Foundation

/// One device a Caracal host lets connect, as `GET /pairing/clients` lists it.
///
/// Devices paired with a PIN and devices paired through Jumpstart are one list
/// on the host, and the entry does not say which way a device came in.
public struct PairedClient: Sendable, Hashable, Identifiable {
    /// What the host calls the device. Only a label: the device never sees it.
    public var name: String
    /// The host's handle for the entry, which unpair and rename take.
    public var uuid: String
    /// SHA-256 over the device's certificate DER, lowercase hex. The only
    /// thing that tells two devices with the same name apart, and how a
    /// client finds its own entry.
    public var fingerprint: String
    public var pairedAt: Date?
    /// False for a device turned off on the host, which keeps its certificate
    /// but may not connect.
    public var enabled: Bool

    public var id: String { uuid }

    public init(name: String, uuid: String, fingerprint: String,
                pairedAt: Date?, enabled: Bool) {
        self.name = name
        self.uuid = uuid
        self.fingerprint = fingerprint
        self.pairedAt = pairedAt
        self.enabled = enabled
    }

    /// Whether this entry is the client whose own certificate hashes to
    /// `fingerprint`. Case-insensitive: Caracal writes lowercase, and nothing
    /// is gained by depending on that.
    public func isClient(withFingerprint fingerprint: String) -> Bool {
        !fingerprint.isEmpty
            && self.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame
    }

    /// The `clients` array of a `GET /pairing/clients` reply.
    static func decodeList(_ data: Data) throws -> [PairedClient] {
        struct Reply: Decodable {
            struct Entry: Decodable {
                var name: String?
                var uuid: String?
                var fingerprint: String?
                var paired_at: Int64?
                var enabled: Bool?
            }
            var clients: [Entry]
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw NvHTTPError.malformedResponse
        }
        return reply.clients.compactMap { entry in
            guard let uuid = entry.uuid, !uuid.isEmpty else { return nil }
            return PairedClient(
                name: entry.name ?? "Unnamed device",
                uuid: uuid,
                fingerprint: entry.fingerprint ?? "",
                pairedAt: entry.paired_at.flatMap {
                    $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil
                },
                enabled: entry.enabled ?? true)
        }
    }
}

/// Why the host refused a rename or an unpair.
public enum PairedClientError: Error, Sendable, Hashable {
    /// The host said no and said why, in words meant for a person.
    case refused(String)
    /// The host has no such route. An older Caracal closes the connection on a
    /// POST it does not know rather than answering 404, so this is also what a
    /// dropped connection to an otherwise reachable host means here.
    case unsupported
}

import Foundation

/// Why a record's pairing is no longer real, in the words the log uses.
///
/// A host that stops recognizing this Mac is the ordinary consequence of
/// reinstalling Caracal on it, or of clearing its paired-client
/// list. The record on this side keeps saying "paired" until a fresh
/// `serverinfo` answer proves otherwise. These are the answers that put the
/// record back to unpaired so the Pair button can come back.
public enum PairingRevocation: Equatable, Sendable {
    /// serverinfo carried a different `uniqueid` than the record holds. The
    /// host's identity is generated with its state file, so a new one means a
    /// new install, and a new install has never heard of this client.
    case hostIdentityChanged(was: String, now: String)

    /// A serverinfo request, made with the client certificate this record pairs
    /// with, came back saying PairStatus 0: the host still holds the
    /// certificate this Mac pinned, but no longer holds this client.
    case hostReportsUnpaired

    public var logDescription: String {
        switch self {
        case .hostIdentityChanged(let was, let now):
            "it now identifies itself as \(now) where this record holds \(was), so its host software was reinstalled"
        case .hostReportsUnpaired:
            "it answered over TLS as a host this client is not paired with"
        }
    }
}

extension HostRecord {
    /// What a fresh serverinfo proves about this record's pairing, or nil when
    /// it proves nothing.
    ///
    /// - Parameter authenticated: whether the TLS request presented this
    ///   client's certificate. PairStatus is only evidence then. The unpinned
    ///   recovery probe intentionally presents no client identity, so the host
    ///   answers 0 even when the saved pairing is healthy.
    public func revocation(from serverInfo: ServerInfo,
                           authenticated: Bool) -> PairingRevocation? {
        guard pairState == .paired else { return nil }
        if let known = hostUUID, let reported = serverInfo.uniqueID, !reported.isEmpty,
           known != reported {
            return .hostIdentityChanged(was: known, now: reported)
        }
        if authenticated, serverInfo.pairStatus == 0 {
            return .hostReportsUnpaired
        }
        return nil
    }
}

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

/// Which machine an answer came from, as far as a record is concerned.
public enum AnswerSource: Equatable, Sendable {
    /// The machine this record describes, or nothing says otherwise.
    case sameMachine
    /// The same PC under a new identity, which is what reinstalling Caracal
    /// leaves behind.
    case reinstalled
    /// Another PC. A router hands an address one machine gave up to the next
    /// one that asks, and a record still holding that address then gets
    /// answers from a stranger.
    case otherMachine
}

extension HostRecord {
    /// Tells a reinstalled host from a different one at the same address.
    ///
    /// Both answer with a uuid this record doesn't hold, and the difference
    /// matters: the first has to be paired again, and treating the second the
    /// same way threw away a good pairing and gave the record another PC's
    /// identity. moonlight-qt ignores any answer with an unexpected uuid. This
    /// recognizes the reinstall too, by the name the PC still has.
    ///
    /// - Parameters:
    ///   - authenticated: Whether the answer came over the pinned certificate,
    ///     which only the paired machine holds.
    ///   - isKnownElsewhere: Whether another record or a live advertisement
    ///     already has the reported uuid.
    public func source(of serverInfo: ServerInfo, authenticated: Bool,
                       isKnownElsewhere: Bool = false) -> AnswerSource {
        guard let known = hostUUID, let reported = serverInfo.uniqueID, !reported.isEmpty,
              known != reported else { return .sameMachine }
        if authenticated { return .reinstalled }
        if isKnownElsewhere { return .otherMachine }
        guard let hostname = serverInfo.hostname, !hostname.isEmpty else { return .otherMachine }
        let isSameName = [name, reportedName].contains {
            $0?.caseInsensitiveCompare(hostname) == .orderedSame
        }
        return isSameName ? .reinstalled : .otherMachine
    }

    /// What a fresh serverinfo proves about this record's pairing, or nil when
    /// it proves nothing.
    ///
    /// - Parameter authenticated: whether the TLS request presented this
    ///   client's certificate. PairStatus is only evidence then. The unpinned
    ///   recovery probe intentionally presents no client identity, so the host
    ///   answers 0 even when the saved pairing is healthy.
    public func revocation(from serverInfo: ServerInfo, authenticated: Bool,
                           isKnownElsewhere: Bool = false) -> PairingRevocation? {
        guard pairState == .paired else { return nil }
        switch source(of: serverInfo, authenticated: authenticated,
                      isKnownElsewhere: isKnownElsewhere) {
        case .otherMachine:
            return nil
        case .reinstalled:
            return .hostIdentityChanged(was: hostUUID ?? "", now: serverInfo.uniqueID ?? "")
        case .sameMachine:
            return authenticated && serverInfo.pairStatus == 0 ? .hostReportsUnpaired : nil
        }
    }
}

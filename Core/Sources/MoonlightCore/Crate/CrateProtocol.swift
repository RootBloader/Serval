import Foundation

/// The Caracal Crate wire contract, shared with Caracal's `src/crate.h`.
///
/// ### Where it runs
///
/// Every route rides the existing mutually authenticated TLS API on TCP 9411.
/// No listener and no firewall port was added. Nothing here touches UDP 9413:
/// that socket carries keyboard, mouse, and cursor messages, and a file's bytes
/// or a retransmission of them queued ahead of a key transition is the one cost
/// this feature is not allowed to have.
///
/// ### The routes
///
/// | Route | Direction | Shape |
/// | --- | --- | --- |
/// | `POST /crate/offer` | client to host | declare a file, receive an id |
/// | `PUT /crate/blob?id=&offset=` | client to host | one byte range |
/// | `GET /crate/blob?id=&offset=&length=` | host to client | one byte range |
/// | `POST /crate/commit` | client to host | finish and verify |
/// | `GET /crate/pull` | host to client | which declared file Windows now needs |
///
/// All of them are refused unless the request certificate is paired *and* owns
/// the stream that is running right now, and all of them die with the desktop
/// session.
///
/// Caracal also answers `GET /crate/digest`, the source file's hash. Serval
/// stopped asking for it in Crate v2: a paste on this Mac is read through the
/// Crate drive as Finder copies, and hashing the whole file after the last
/// byte held Finder at 100% for as long as the file took to read twice.
///
/// ### Why ranges rather than one body
///
/// A transfer is many bounded ranges rather than one long request, for three
/// reasons that all matter more than elegance:
///
/// - **The host has one HTTPS event thread.** A range is small enough to hand
///   to a worker and forget; a multi-gigabyte body is not.
/// - **Ranges can be in flight at once** on separate connections, which is what
///   keeps a transfer from being limited by one TCP stream's congestion window.
/// - **A bounded range bounds the memory** one request can cost either side,
///   whatever the other one asks for.
public enum CrateProtocol {
    public static let offerPath = "crate/offer"
    public static let blobPath = "crate/blob"
    public static let commitPath = "crate/commit"
    public static let pullPath = "crate/pull"

    /// The largest single range either side will move. Matches
    /// `crate::MAX_RANGE_BYTES`; the host refuses anything larger.
    public static let maxRangeBytes = 8 * 1024 * 1024

    /// How many ranges are in flight at once.
    ///
    /// Four rather than the eight or ten the parallel-transfer literature
    /// suggests, because that literature is about lossy wide-area paths. On the
    /// low-latency LAN this runs over, one stream is often already enough, and
    /// the reason for using several here is isolation rather than throughput:
    /// several bounded requests keep the host's single event thread free in a
    /// way one enormous one cannot. Worth measuring before raising.
    public static let concurrentRanges = 4

    /// Per-range ceiling. Generous: the host may be pacing itself against the
    /// rate ceiling, and a range that is being deliberately slowed is not a
    /// range that has failed.
    public static let rangeTimeout: TimeInterval = 60

    /// Ceiling for the commit, which hashes the whole file on the host.
    public static let commitTimeout: TimeInterval = 300

    /// Ceiling for the pull poll, comfortably past the host's own twenty
    /// seconds so a normal "nothing yet" is an answer rather than a timeout.
    public static let pullTimeout: TimeInterval = 35

    /// The most entries one copy **to the PC** may carry. Matches Caracal's
    /// `MAX_ENTRIES_FROM_CLIENT`, and refusing here first turns a rejected paste
    /// into a refused copy, which is the earlier and more explainable of the two.
    ///
    /// Outgoing and incoming limits are separate numbers. Caracal carries
    /// 250,000 entries *out* and 12,000 *in*; checking outgoing copies against
    /// anything larger would mean Serval offered sets the host can only ever
    /// refuse, and the refusal comes back as a bare 409 that reads as "stream
    /// ended".
    public static let maxEntriesToHost = 12_000

    /// The most entries one copy **from the PC** may carry. Matches Caracal's
    /// `MAX_ENTRIES_TO_CLIENT`. It was 20,000 while a File Provider presented
    /// the copy one entry at a time; the Crate drive builds it in memory.
    public static let maxEntriesFromHost = 250_000
}

/// What the host answers a `POST /crate/offer` with.
public struct CrateOffer: Sendable, Equatable {
    public let id: String
    /// The name as the host sanitised it, which may differ from what was asked
    /// for. Windows forbids characters macOS allows.
    public let name: String
    /// For a folder, the entries the host recorded, in the order they were
    /// declared. Empty for a single file.
    ///
    /// The order is the contract on the Windows side too: a
    /// `FILEGROUPDESCRIPTORW` is an ordered array and Explorer fetches by index
    /// into it, so entry *n* here is what index *n* will ask for.
    public let entries: [CrateOfferEntry]

    public init(id: String, name: String, entries: [CrateOfferEntry] = []) {
        self.id = id
        self.name = name
        self.entries = entries
    }

    public static func decode(_ data: Data) throws -> CrateOffer {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty else {
            throw CrateError.malformedResponse
        }
        var entries: [CrateOfferEntry] = []
        if let listed = object["entries"] as? [[String: Any]] {
            for item in listed {
                guard let path = item["path"] as? String, !path.isEmpty else {
                    throw CrateError.malformedResponse
                }
                let isDirectory = item["directory"] as? Bool ?? false
                // A file entry without a transfer id is unsendable, and a set is
                // whole or nothing — so a manifest missing one is malformed
                // rather than partially usable.
                let transfer = item["id"] as? String ?? ""
                guard isDirectory || !transfer.isEmpty else {
                    throw CrateError.malformedResponse
                }
                entries.append(CrateOfferEntry(
                    path: path, transferID: transfer, isDirectory: isDirectory,
                    byteCount: (item["size"] as? NSNumber)?.uint64Value ?? 0))
            }
        }
        return CrateOffer(id: id, name: object["name"] as? String ?? "", entries: entries)
    }
}

/// One entry of a folder, as the host recorded it.
public struct CrateOfferEntry: Sendable, Hashable {
    /// The host's sanitised relative path, which may differ from what was sent:
    /// Windows forbids characters macOS allows, at every level of a tree.
    public let path: String
    /// The transfer carrying this entry. Empty for a directory, which has no
    /// bytes — the other side creates it from the manifest alone.
    public let transferID: String
    public let isDirectory: Bool
    public let byteCount: UInt64

    public init(path: String, transferID: String, isDirectory: Bool, byteCount: UInt64) {
        self.path = path
        self.transferID = transferID
        self.isDirectory = isDirectory
        self.byteCount = byteCount
    }
}

/// A file — or a folder — the host is offering, as named in a clipboard event.
public struct CrateFileDescriptor: Sendable, Hashable {
    public let id: String
    public let name: String
    public let byteCount: UInt64
    /// For a folder, its entries with parents before children. Empty for a file.
    ///
    /// The bytes of an entry are fetched by *its own* transfer id, exactly as a
    /// lone file's are, so nothing downstream needed a second code path.
    public let entries: [CrateOfferEntry]

    /// How many entries the host's walk left behind because their paths could
    /// not be represented on this side.
    ///
    /// The host drops these rather than refusing the whole folder, which is the
    /// right trade - one path past `MAX_PATH` should not cost a nineteen-thousand
    /// file copy - but it only ever said so in its own log. A folder arriving
    /// eight thousand files short with nothing said about it is the failure
    /// nobody can see, so the count travels with the manifest now.
    public let skippedCount: UInt64

    public var isFolder: Bool { !entries.isEmpty }

    public init(id: String, name: String, byteCount: UInt64,
                entries: [CrateOfferEntry] = [], skippedCount: UInt64 = 0) {
        self.id = id
        self.name = name
        self.byteCount = byteCount
        self.entries = entries
        self.skippedCount = skippedCount
    }
}

/// What can go wrong.
///
/// The cases are kept apart because the **log** needs to tell a refused
/// transfer from a corrupted one. The overlay does not: whichever of these
/// happened, the file is not on the clipboard and there is exactly one thing
/// the person can do about it, which is try again. So they all say
/// ``CrateError/pasteFailedMessage``.
///
/// The pill does not distinguish them: "The file did not survive the transfer"
/// invites a bug report about the network when the real answer is in the
/// session log, and no wording changes what anybody would do next.
public enum CrateError: Error, Sendable, Equatable {
    /// No stream is running, or this client does not own the one that is.
    case notStreaming
    /// The host refused the file before any bytes moved.
    case refused
    /// Bytes arrived and did not match the host's hash of the source.
    case corrupted
    /// The host declined the offer itself, rather than the session.
    ///
    /// Kept apart from ``notStreaming`` because they arrive as the same 409 and
    /// mean opposite things: one is "nothing is streaming", the other is "the
    /// stream is fine and this copy is too big". Only the body tells them apart,
    /// and reporting the second as the first sent people after the network.
    case offerRefused
    /// The host said something this build could not read.
    case malformedResponse
    /// The host does not have this route. Means the two halves are from
    /// different builds, which is a real thing to say plainly: Serval and
    /// Caracal ship as a matched pair, and a Mac that asks for a hash the PC
    /// cannot produce should name that rather than blaming the network.
    case unsupportedByHost
    /// Anything else: a socket, a timeout, a disk.
    case transportFailed

    /// Whether asking again could plausibly succeed.
    ///
    /// A dropped connection or a truncated answer is the network having a bad
    /// moment, and one range of a hundred and eighteen having a bad moment
    /// must not cost the whole file. Everything else is a decision the host
    /// has already made — it is not the stream owner, nothing is streaming, or
    /// the bytes disagreed with the hash — and no amount of asking changes any
    /// of those.
    public var isWorthRetrying: Bool {
        switch self {
        case .transportFailed, .malformedResponse: true
        case .notStreaming, .refused, .offerRefused, .corrupted, .unsupportedByHost: false
        }
    }

    /// The one thing the overlay says about a file that did not make it.
    ///
    /// Never mentions a route, an id, a sequence, or which end failed.
    public static let pasteFailedMessage = "The file could not be pasted"

    /// The one refusal with a different answer.
    ///
    /// Named separately from ``pasteFailedMessage`` because it is the only case
    /// here where "try again" is wrong: the same folder refused for its size
    /// will be refused identically every time, and the person needs to know to
    /// copy less of it rather than to retry.
    public static let copyTooLargeMessage =
        "That copy holds more than \(CrateProtocol.maxEntriesToHost) files and folders, "
        + "which is more than Windows takes in one go. Copy a smaller part of it."

    /// What the overlay says.
    public var overlayMessage: String {
        switch self {
        case .offerRefused: Self.copyTooLargeMessage
        default: Self.pasteFailedMessage
        }
    }
}

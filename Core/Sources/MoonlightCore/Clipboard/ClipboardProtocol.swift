import Foundation

/// The Universal Clipboard wire contract, shared with Caracal's
/// `src/clipboard.h`.
///
/// ### Where it runs
///
/// Both directions ride the existing mutually authenticated TLS API on TCP
/// 9411. Nothing here touches UDP 9413: that socket carries keyboard, mouse,
/// and cursor messages, and a clipboard payload or its retransmission sitting
/// ahead of a key transition is the one cost this feature is not allowed to
/// have.
///
/// ### The routes
///
/// | Route | Direction | Shape |
/// | --- | --- | --- |
/// | `POST /clipboard/text` | client to host | upload, answered once Windows has the text |
/// | `GET /clipboard/events?after=<sequence>` | host to client | long poll, answered when the broker publishes |
/// | `PUT /clipboard/blob?uti=<type>` | client to host | one representation of a rich copy, answered with its id |
/// | `GET /clipboard/blob?id=<id>` | host to client | one representation of a rich copy, whole |
///
/// Both are refused unless the request certificate is paired *and* owns the
/// stream that is running right now. See ``ClipboardTransportError``.
///
/// ### The item
///
/// One item is the unit both sides exchange. The host's broker owns the
/// sequence: it is monotonically increasing, it is scoped to one desktop
/// session, and it is what decides a race. Only the latest item is kept.
///
/// ```json
/// {"sequence":7,"origin":"host","id":"h-7","kind":"text","byteCount":5,"text":"hello"}
/// ```
///
/// A long poll can also answer with a bare cursor advance, which is how the
/// client learns that the newest item is its own upload and there is nothing
/// to apply:
///
/// ```json
/// {"sequence":6,"origin":"client"}
/// ```
public enum ClipboardProtocol {
    /// `POST` path for a client-to-host upload.
    public static let uploadPath = "clipboard/text"
    /// `GET` path for the host-to-client long poll.
    public static let eventsPath = "clipboard/events"
    /// `PUT` and `GET` path for one representation of a rich copy.
    public static let blobPath = "clipboard/blob"

    /// The most one rich copy may carry, across all its representations. The
    /// host refuses more, so this side leaves the largest out first rather than
    /// sending bytes that will be thrown away.
    public static let maxRichBytes = 64 * 1024 * 1024

    /// The ceiling on moving one representation. Generous: it is a whole
    /// image in one request, and a busy link can take a while over the largest.
    public static let blobTimeout: TimeInterval = 60

    /// The type every rich copy's plain text travels as, in both directions.
    public static let plainTextType = "public.utf8-plain-text"

    /// How long a single long poll may stay open before the host answers with
    /// nothing and the client asks again.
    ///
    /// Short enough that a NAT or a router idle timer never gets to reap the
    /// connection first, long enough that the re-poll rate is a handful of
    /// requests a minute rather than a poll loop.
    public static let longPollSeconds = 25

    /// The client's request ceiling for one long poll. Comfortably past the
    /// host's own timeout so an answer that is on its way is never abandoned as
    /// a transport failure.
    public static let longPollTimeout: TimeInterval = 40

    /// The ceiling on an upload. The host answers only once the Windows
    /// clipboard thread has actually applied the text, and that thread retries
    /// briefly while another process owns the clipboard.
    public static let uploadTimeout: TimeInterval = 10
}

/// Which side produced an item.
public enum ClipboardOrigin: String, Codable, Sendable, Hashable {
    case host
    case client
}

/// What an item carries.
///
/// One case today. The wire field is a string rather than a flag so a host
/// running a newer protocol can name a kind this build has never heard of and
/// be ignored instead of misread.
public enum ClipboardPayloadKind: String, Codable, Sendable, Hashable {
    case text
    /// A file. The item carries no bytes: it names a Caracal Crate transfer,
    /// and the bytes move over Crate's own routes on the same port. Keeping the
    /// file out of the clipboard item is what stops a long poll from ever
    /// carrying a gigabyte.
    case file
    /// A copy the host declined before anything moved.
    ///
    /// Carries no transfer and no bytes: `text` is the reason, already written
    /// for a person to read. It exists because the alternative was silence — a
    /// folder too big for the host to offer produced a warning in the host's
    /// own log and nothing at all on this Mac, so pressing Command-C looked
    /// identical to a copy that had worked.
    case refused
    /// A copy carried as several representations of the same thing.
    ///
    /// A screenshot, an image out of a browser, a paragraph with styling. Each
    /// representation names a blob on the host holding its bytes, moved on the
    /// clipboard's own `/clipboard/blob` routes, so rich copies need nothing
    /// from Caracal Crate on either side.
    ///
    /// Sent eagerly, unlike `.file`. A file is offered and fetched only if
    /// somebody pastes it, because a file can be a gigabyte; a copied image is
    /// small, is pasted into an application rather than onto a disk, and has to
    /// be there the instant Command-V is pressed.
    case rich
}

/// One representation inside a `.rich` item: what it is, and where its bytes are.
public struct ClipboardRepresentationRef: Codable, Sendable, Hashable {
    /// Spelled out rather than synthesised. These three names are the contract
    /// with Caracal, and a rename on this side must not silently become a wire
    /// change — the same reason ``ClipboardItem`` keeps its own `WireEntry`.
    private enum CodingKeys: String, CodingKey {
        case uti
        case blobID = "id"
        case byteCount = "size"
    }

    /// The macOS uniform type identifier. The wire speaks UTIs in both
    /// directions and each side maps to its own clipboard formats, so neither
    /// platform's naming leaks into the protocol.
    public var uti: String
    /// The host's blob holding this representation's bytes.
    public var blobID: String
    public var byteCount: UInt64

    public init(uti: String, blobID: String, byteCount: UInt64) {
        self.uti = uti
        self.blobID = blobID
        self.byteCount = byteCount
    }
}

/// One clipboard item, as it crosses the wire.
public struct ClipboardItem: Sendable, Hashable {
    /// Unique for the item, assigned by the host's broker. Diagnostics only;
    /// it never reaches the interface.
    public var id: String
    public var origin: ClipboardOrigin
    /// The broker's session sequence. Monotonically increasing, memory-only,
    /// and reset when the desktop session ends.
    public var sequence: UInt64
    public var kind: ClipboardPayloadKind
    /// UTF-8 byte count for text, or the file's size in bytes.
    public var byteCount: Int
    /// The text, for a `.text` item. Empty for a `.file` item.
    public var text: String
    /// The Crate transfer this item names, for a `.file` item.
    public var file: CrateFileDescriptor?
    /// Every representation of a `.rich` item, richest first. Empty otherwise.
    public var representations: [ClipboardRepresentationRef]

    public init(id: String, origin: ClipboardOrigin, sequence: UInt64,
                kind: ClipboardPayloadKind = .text, byteCount: Int, text: String,
                file: CrateFileDescriptor? = nil,
                representations: [ClipboardRepresentationRef] = []) {
        self.id = id
        self.origin = origin
        self.sequence = sequence
        self.kind = kind
        self.byteCount = byteCount
        self.text = text
        self.file = file
        self.representations = representations
    }
}

/// What one long poll came back with.
public enum ClipboardEvent: Sendable, Hashable {
    /// An item to apply to this Mac's pasteboard.
    case item(ClipboardItem)
    /// The newest item is this client's own upload. Nothing to apply; the
    /// cursor moves past it so the next poll waits for something new.
    case cursor(sequence: UInt64)
    /// The poll's own timeout expired with nothing published. Ask again.
    case idle
}

/// What the host said about an upload.
public struct ClipboardUploadReceipt: Sendable, Hashable {
    /// The sequence the broker assigned. The client's poll cursor moves here,
    /// so its own upload is never delivered back to it.
    public var sequence: UInt64
    public var id: String
    /// Whether Windows actually took the text. False means the clipboard was
    /// held by another process for longer than the host was willing to retry,
    /// and a paste must not go ahead.
    public var applied: Bool

    public init(sequence: UInt64, id: String, applied: Bool) {
        self.sequence = sequence
        self.id = id
        self.applied = applied
    }
}

/// Why a clipboard request could not be served.
public enum ClipboardTransportError: Error, Sendable, Hashable {
    /// The host does not recognize this client's certificate at all.
    case unpaired
    /// Paired, but some other client owns the stream that is running.
    case notStreamOwner
    /// No stream is running, so there is no desktop session to share a
    /// clipboard with.
    case noActiveSession
    /// The payload was not valid UTF-8, or its byte count disagreed with the
    /// bytes, or the host could not represent it as UTF-16.
    case invalidPayload
    /// Any other status the host returned.
    case serverError(code: Int)
    /// The request never completed.
    case unreachable
}

// MARK: - Coding

/// Strict UTF-8 handling for the wire.
///
/// `String(decoding:as:)` substitutes U+FFFD for anything malformed, which is
/// exactly the lossy behavior a clipboard must not have: a user who copies a
/// byte sequence Windows produced and this Mac cannot read should be told the
/// transfer failed, not handed replacement characters. Every conversion here
/// refuses instead.
public enum ClipboardText {
    /// Decodes bytes as UTF-8, or nil if any byte is not part of a valid
    /// sequence.
    public static func decode(_ bytes: [UInt8]) -> String? {
        String(bytes: bytes, encoding: .utf8)
    }

    /// Decodes data as UTF-8, or nil if it is malformed.
    public static func decode(_ data: Data) -> String? {
        String(data: data, encoding: .utf8)
    }

    /// The UTF-8 byte count of a string. Swift strings are already valid
    /// Unicode, so this cannot fail; it exists so the count on the wire and the
    /// count used locally come from one place.
    public static func byteCount(of text: String) -> Int {
        text.utf8.count
    }

    /// Whether a string survives a round trip through UTF-16 without loss.
    ///
    /// Windows stores `CF_UNICODETEXT` as UTF-16, so a scalar that has no
    /// UTF-16 representation could not be applied there. Swift's `String`
    /// cannot hold an unpaired surrogate, so in practice this passes for
    /// everything the pasteboard can produce; it is checked anyway because the
    /// host performs the same check in the other direction and a silent
    /// disagreement between the two is worse than a refusal.
    public static func isRepresentableInUTF16(_ text: String) -> Bool {
        String(utf16CodeUnits: Array(text.utf16), count: text.utf16.count) == text
    }
}

extension ClipboardItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, origin, sequence, kind, byteCount, text, crateId, name, entries, skipped
        case representations
    }


    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        origin = try container.decode(ClipboardOrigin.self, forKey: .origin)
        sequence = try container.decode(UInt64.self, forKey: .sequence)
        kind = try container.decode(ClipboardPayloadKind.self, forKey: .kind)
        byteCount = try container.decode(Int.self, forKey: .byteCount)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        // Every kind but `.rich` leaves this empty, so it is set once here
        // rather than in each arm below.
        representations = []

        switch kind {
        case .text:
            // The count is the check, not decoration. A body that arrived short
            // or was re-encoded on the way is refused rather than pasted.
            guard ClipboardText.byteCount(of: text) == byteCount else {
                throw DecodingError.dataCorruptedError(
                    forKey: .byteCount, in: container,
                    debugDescription: "byteCount disagrees with the text")
            }
            file = nil
        case .refused:
            // No byteCount check. The count a refusal carries is the length of
            // the reason, not of a payload that has to match, and a refusal
            // thrown out for disagreeing with it would be the same silence this
            // case exists to end.
            file = nil
        case .rich:
            let listed = try container.decodeIfPresent([ClipboardRepresentationRef].self,
                                                       forKey: .representations) ?? []
            // A rich item with nothing in it is malformed rather than empty.
            // Applying one would clear this Mac's pasteboard and put nothing
            // back, which loses whatever was there for no reason.
            guard !listed.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .representations, in: container,
                    debugDescription: "a rich item must carry at least one representation")
            }
            // Every representation is fetched by id. One without a blob
            // cannot be, and a set that arrives short is worse than one that
            // does not arrive: the paste would silently lose a format the
            // receiving application might have been the only one to want.
            guard listed.allSatisfy({ !$0.blobID.isEmpty && !$0.uti.isEmpty }) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .representations, in: container,
                    debugDescription: "a representation must name a type and a blob")
            }
            representations = listed
            file = nil
        case .file:
            // A file item carries no bytes at all: byteCount is the file's
            // size, and the id names the Crate transfer that has them.
            guard let crateId = try container.decodeIfPresent(String.self, forKey: .crateId),
                  !crateId.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .crateId, in: container,
                    debugDescription: "a file item must name a Crate transfer")
            }
            // A folder carries its manifest. Absent for a single file, which is
            // what keeps that shape byte-identical to before folders existed.
            var entries: [CrateOfferEntry] = []
            if let listed = try container.decodeIfPresent([WireEntry].self, forKey: .entries) {
                entries = try listed.map {
                    // A file entry with no transfer cannot be fetched, and a set
                    // is whole or nothing — so this is malformed rather than
                    // partially usable.
                    guard $0.directory == true || !($0.id ?? "").isEmpty else {
                        throw DecodingError.dataCorruptedError(
                            forKey: .entries, in: container,
                            debugDescription: "a file entry must name a Crate transfer")
                    }
                    return CrateOfferEntry(path: $0.path, transferID: $0.id ?? "",
                                           isDirectory: $0.directory == true,
                                           byteCount: $0.size ?? 0)
                }
            }
            file = CrateFileDescriptor(
                id: crateId,
                name: try container.decodeIfPresent(String.self, forKey: .name) ?? "file",
                byteCount: UInt64(max(0, byteCount)),
                entries: entries,
                // Absent from a Caracal older than this Serval, which reads as
                // "nothing was dropped" - the same answer that build would have
                // given, rather than a decode failure over a count.
                skippedCount: try container.decodeIfPresent(UInt64.self, forKey: .skipped) ?? 0)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(origin, forKey: .origin)
        try container.encode(sequence, forKey: .sequence)
        try container.encode(kind, forKey: .kind)
        try container.encode(byteCount, forKey: .byteCount)
        try container.encode(text, forKey: .text)
        if !representations.isEmpty {
            try container.encode(representations, forKey: .representations)
        }
        if let file {
            try container.encode(file.id, forKey: .crateId)
            try container.encode(file.name, forKey: .name)
            if !file.entries.isEmpty {
                try container.encode(file.entries.map {
                    WireEntry(path: $0.path, id: $0.transferID.isEmpty ? nil : $0.transferID,
                              size: $0.isDirectory ? nil : $0.byteCount,
                              directory: $0.isDirectory ? true : nil)
                }, forKey: .entries)
            }
        }
    }

    /// One manifest entry exactly as the host writes it: a directory carries no
    /// id and no size, which is what marks it as carrying no bytes.
    private struct WireEntry: Codable {
        let path: String
        let id: String?
        let size: UInt64?
        let directory: Bool?
    }
}

/// The body a client sends to `POST /clipboard/text`.
///
/// A file upload names a Crate transfer that has already been committed, so
/// this route never carries the bytes themselves. The host turns the path into
/// a `CF_HDROP` on the Windows clipboard.
public struct ClipboardUploadBody: Codable, Sendable, Hashable {
    public var kind: ClipboardPayloadKind
    public var byteCount: Int
    public var text: String
    public var name: String?
    /// The Crate transfer this item names, when the file has been **declared
    /// but not sent**.
    ///
    /// A lazy Mac-to-Windows copy has no host path yet — there is nothing at
    /// one — so the host publishes a promise instead of a path, and this is how
    /// it knows which transfer to pull when somebody reads it.
    public var transferID: String?

    /// Every representation of a `.rich` upload. Absent for every other kind.
    public var representations: [ClipboardRepresentationRef]?

    public init(text: String) {
        self.kind = .text
        self.byteCount = ClipboardText.byteCount(of: text)
        self.text = text
    }

    /// A copy carried as several representations, all of them already sent
    /// with `PUT /clipboard/blob`.
    ///
    /// Unlike a file, these are not a promise. The bytes are on the host by the
    /// time this is uploaded, so a paste over there needs no round trip back.
    public init(rich representations: [ClipboardRepresentationRef]) {
        self.kind = .rich
        self.byteCount = Int(representations.reduce(UInt64(0)) { $0 + $1.byteCount })
        self.text = ""
        self.representations = representations
    }

    /// A file **declared** to the host and not sent.
    ///
    /// The host publishes a promise for it. Nothing crosses the network until
    /// somebody on that side actually reads it, at which point the host asks
    /// for the bytes over `GET /crate/pull`.
    public init(declared transferID: String, name: String, byteCount: UInt64) {
        self.kind = .file
        self.byteCount = Int(min(byteCount, UInt64(Int.max)))
        self.text = ""
        self.name = name
        self.transferID = transferID
    }

}

extension ClipboardUploadReceipt: Codable {}

/// The body `GET /clipboard/events` answers with.
///
/// Decoded leniently in one respect: an item whose `kind` this build does not
/// know is reported as a cursor advance rather than an error, so a newer host
/// that starts publishing another payload kind moves this client's cursor along
/// instead of wedging its poll loop. `text` and `file` are both understood
/// here; anything else still takes that path.
public enum ClipboardEventBody {
    public static func decode(_ data: Data) throws -> ClipboardEvent {
        let decoder = JSONDecoder()
        if let item = try? decoder.decode(ClipboardItem.self, from: data),
           item.origin == .host {
            return .item(item)
        }
        struct Cursor: Decodable {
            var sequence: UInt64
        }
        guard let cursor = try? decoder.decode(Cursor.self, from: data) else {
            throw ClipboardTransportError.invalidPayload
        }
        return .cursor(sequence: cursor.sequence)
    }
}

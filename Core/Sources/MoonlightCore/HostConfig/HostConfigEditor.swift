import Foundation

/// A 200 from `POST /config`: the new version token and which of the written
/// keys landed where. The buckets are the host's account, not the schema's:
/// a live-declared key the host could not apply mid-session comes back in
/// `pendingStream`, and the client believes the bucket.
public struct HostConfigWriteReply: Sendable, Hashable {
    public var configVersion: String
    /// Applied now, including mid-stream.
    public var applied: [String]
    /// Read when the next stream starts.
    public var pendingStream: [String]
    /// Read when the host restarts. Feeds the standing restart banner.
    public var pendingRestart: [String]

    public init(configVersion: String, applied: [String] = [],
                pendingStream: [String] = [], pendingRestart: [String] = []) {
        self.configVersion = configVersion
        self.applied = applied
        self.pendingStream = pendingStream
        self.pendingRestart = pendingRestart
    }

    static func decode(_ data: Data) throws -> HostConfigWriteReply {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        return HostConfigWriteReply(configVersion: wire.configVersion,
                                    applied: wire.applied ?? [],
                                    pendingStream: wire.pendingStream ?? [],
                                    pendingRestart: wire.pendingRestart ?? [])
    }

    private struct Wire: Decodable {
        var configVersion: String
        var applied: [String]?
        var pendingStream: [String]?
        var pendingRestart: [String]?

        enum CodingKeys: String, CodingKey {
            case configVersion = "config_version"
            case applied
            case pendingStream = "pending_stream"
            case pendingRestart = "pending_restart"
        }
    }
}

/// One entry of a 400's `errors` array. A rejected request writes nothing:
/// the host refuses the whole POST on any error, so every error here maps to
/// a row that still holds its pending edit.
public struct HostConfigWriteRejection: Sendable, Hashable {
    /// The key the error is about, when the host named one.
    public var key: String?
    public var message: String

    public init(key: String?, message: String) {
        self.key = key
        self.message = message
    }

    static func decodeList(_ data: Data) -> [HostConfigWriteRejection] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errors = root["errors"] as? [Any] else {
            return []
        }
        return errors.compactMap { entry in
            if let text = entry as? String {
                return HostConfigWriteRejection(key: nil, message: text)
            }
            guard let object = entry as? [String: Any] else { return nil }
            let key = object["key"] as? String
            let message = (object["message"] as? String)
                ?? (object["error"] as? String)
                ?? key.map { "The host rejected the value for \($0)." }
            guard let message else { return nil }
            return HostConfigWriteRejection(key: key, message: message)
        }
    }
}

/// What `POST /config` came back with.
public enum HostConfigPostOutcome: Sendable, Hashable {
    /// 200: written. Adopt the token and clear the dirty set.
    case written(HostConfigWriteReply)
    /// 409: the token was stale, someone else wrote first. Nothing was
    /// written; fetch fresh, rebase, and never merge silently.
    case stale
    /// 400: nothing was written; each error names its row.
    case rejected([HostConfigWriteRejection])
}

/// A dirty key whose base value moved while the edit sat unapplied: someone
/// else wrote the same key first. The user picks; the client never merges.
public struct HostConfigConflict: Sendable, Hashable {
    public var key: String
    /// What this client wants to write.
    public var pendingValue: HostConfigJSON
    /// The raw host value the edit was based on. Nil when the key was absent.
    public var basedOn: String?
    /// The raw host value now. Nil when the other writer removed the key.
    public var hostValue: String?
}

/// The local edit state over one fetched document: the dirty set, the token,
/// and the rebase rules for a stale write. Pure state, no networking; the
/// Settings tab drives it and `NvHTTPClient` carries its bodies.
public struct HostConfigEditor: Sendable, Hashable {
    /// One pending edit and the host value it was made against, which is what
    /// a 409 rebase compares to tell "still my edit" from "conflict".
    public struct Edit: Sendable, Hashable {
        /// The value to write. `.null` asks the host to remove the key,
        /// which is how a row goes back to its default.
        public var value: HostConfigJSON
        /// Raw host value at edit time; nil when the key was not in `values`.
        public var basedOn: String?
    }

    public private(set) var document: HostConfigDocument
    public private(set) var edits: [String: Edit] = [:]

    public init(document: HostConfigDocument) {
        self.document = document
    }

    public var isDirty: Bool { !edits.isEmpty }
    public var dirtyKeys: [String] { edits.keys.sorted() }

    /// Stage a value for one key. Never sends anything; Apply does.
    public mutating func set(_ key: String, to value: HostConfigJSON) {
        // An action is a command with no stored value, so it has nothing to
        // stage. Refusing it here is what keeps it out of the dirty count,
        // out of Apply's body, and out of the hazard and revert passes that
        // walk the edits; `commandBody(for:)` sends it instead.
        if document.key(named: key)?.isAction == true { return }
        // The base is captured on the first edit of the key and kept across
        // re-edits, so a 409 still compares against the value the user was
        // looking at when they started changing it.
        let basedOn = edits[key]?.basedOn ?? document.values[key]
        edits[key] = Edit(value: value, basedOn: basedOn)
    }

    /// Stage a reset to the schema default, which writes JSON null.
    public mutating func reset(_ key: String) {
        set(key, to: .null)
    }

    /// Drop a pending edit without writing anything.
    public mutating func discard(_ key: String) {
        edits[key] = nil
    }

    public mutating func discardAll() {
        edits = [:]
    }

    /// The staged value for a key, when one exists.
    public func pendingValue(for key: String) -> HostConfigJSON? {
        edits[key]?.value
    }

    /// `POST /config` body: the version token and the dirty keys only. Clean
    /// keys never ride along, so two clients editing different keys cannot
    /// overwrite each other's work by accident.
    public func postBody() throws -> Data {
        let body = HostConfigJSON.object([
            "config_version": .string(document.configVersion),
            "settings": .object(edits.mapValues { $0.value })
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(body)
    }

    /// `POST /config` body for one action key: the version token and that key
    /// set to true, which is what running a command looks like on this route.
    /// It carries nothing else, so pressing a button never writes somebody's
    /// unapplied edits along with it.
    public func commandBody(for key: String) throws -> Data {
        let body = HostConfigJSON.object([
            "config_version": .string(document.configVersion),
            "settings": .object([key: .bool(true)])
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(body)
    }

    /// A command write landed: take the host's new token and leave the dirty
    /// set alone. An action stores no value, so no pending edit's base moved
    /// underneath it, and clearing them would throw away work the user never
    /// asked to send.
    public mutating func adoptCommandVersion(_ reply: HostConfigWriteReply) {
        document.configVersion = reply.configVersion
    }

    /// A 200 landed: commit the values the host accepted into the local
    /// document, adopt its new token, and clear the dirty set. The caller may
    /// still refetch for canonical spelling, but controls must show the value
    /// that was written while that fetch runs, or while a restart makes the
    /// host temporarily unavailable.
    public mutating func adopt(_ reply: HostConfigWriteReply) {
        for (key, edit) in edits {
            if edit.value == .null {
                document.values[key] = nil
            } else {
                document.values[key] = edit.value.editableText
            }
        }
        document.configVersion = reply.configVersion
        edits = [:]
    }

    /// A 409 landed: someone else wrote first, and this rebases onto their
    /// result. Each dirty key whose host value moved since the edit was made
    /// becomes a conflict for the user to settle; a dirty key the other
    /// writer left alone keeps its pending edit and rides the fresh token.
    /// Nothing is merged silently, and there is no force path; the host has
    /// none either.
    public mutating func rebase(onto fresh: HostConfigDocument) -> [HostConfigConflict] {
        var conflicts: [HostConfigConflict] = []
        var kept: [String: Edit] = [:]
        for (key, edit) in edits {
            let hostValue = fresh.values[key]
            if hostValue == edit.basedOn {
                // Rebase the edit onto the fresh document so a second 409
                // still compares against what the user saw.
                kept[key] = edit
            } else {
                conflicts.append(HostConfigConflict(key: key, pendingValue: edit.value,
                                                    basedOn: edit.basedOn, hostValue: hostValue))
            }
        }
        document = fresh
        edits = kept
        return conflicts.sorted { $0.key < $1.key }
    }

    /// Replace the document wholesale after a refetch with no edits at risk.
    public mutating func reload(_ fresh: HostConfigDocument) {
        document = fresh
        edits = [:]
    }
}

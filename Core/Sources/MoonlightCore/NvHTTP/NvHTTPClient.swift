import Crypto
import Foundation
import Security
import Synchronization
import os

/// URLSession client for Caracal's TLS host API.
///
/// Every request uses TLS on 9411. Before pairing, the PIN challenge proves
/// the self-signed host certificate. After pairing, every request pins that
/// exact certificate and presents the client's identity.
public struct NvHTTPClient: Sendable {
    /// Fixed client id every moonlight client sends. Hosts identify clients
    /// by certificate, not by this value.
    static let uniqueID = "0123456789ABCDEF"

    /// Per-request ceiling for ordinary calls. moonlight-qt uses 5 seconds for
    /// the host API; 10 leaves room for a busy host without hanging the UI.
    /// Foundation's own default is 60, which is both too long here and far too
    /// short for the one request that waits on a human.
    public static let defaultTimeout: TimeInterval = 10

    /// Ceiling for the host list's background status poll over LAN, where a
    /// live host answers in milliseconds.
    public static let localStatusPollTimeout: TimeInterval = 2

    /// Ceiling for the host list's background status poll over WAN/remote
    /// paths.
    public static let statusPollTimeout: TimeInterval = 4

    /// Ceiling for `getservercert`. Sunshine holds that response open until
    /// the user types the PIN into its web UI, so the request has to outlast
    /// somebody walking to another machine. moonlight-qt waits forever; ten
    /// minutes bounds the wait while still being longer than anyone takes.
    public static let pinEntryTimeout: TimeInterval = 600

    /// Starting a game is not a quick request: the host has to launch the
    /// process and bring up an encoder before it answers, which takes longer
    /// than any other call in this client. ``defaultTimeout`` is sized for a
    /// UI that must not hang, and applying it here turns a normal launch into
    /// a spurious timeout.
    public static let launchTimeout: TimeInterval = 60


    public let address: HostAddress

    private let recorder: (any NvHTTPRecording)?
    private let transport: NvHTTPTransport
    /// Kept to answer ``ownCertificateFingerprint()``; the transport holds its
    /// own reference for the handshake.
    private let credentials: (any TLSCredentialProviding)?
    public init(address: HostAddress,
                credentials: (any TLSCredentialProviding)?,
                pinnedServerCertDER: Data?,
                urlSession: URLSession? = nil,
                recorder: (any NvHTTPRecording)? = nil) {
        self.address = address
        self.recorder = recorder
        self.credentials = credentials
        if let urlSession {
            self.transport = NvHTTPTransport(borrowing: urlSession)
        } else {
            self.transport = NvHTTPTransport(credentials: credentials,
                                             pinnedServerCertDER: pinnedServerCertDER)
        }
    }

    /// Makes every later request open a new connection rather than reuse one
    /// from the pool. Requests already running are left alone.
    ///
    /// A pooled connection outlives the interface it was opened on. After
    /// undocking mid-stream, a reconnect's `serverinfo` can be handed the
    /// connection opened over the dock's Ethernet, which no longer has a path,
    /// and spend its whole 10-second timeout on it while Wi-Fi is up and the
    /// host is reachable.
    public func dropPooledConnections() async {
        await transport.session.flush()
        if let bulk = transport.existingBulkSession, bulk !== transport.session {
            await bulk.flush()
        }
    }

    /// GET /serverinfo. The reply must identify the current Caracal protocol.
    ///
    /// Interactive address entry supplies a shorter timeout than background
    /// host monitoring. Both use the same endpoint, but a person waiting on a
    /// sheet should not inherit the general API's ten-second ceiling.
    public func serverInfo(timeout: TimeInterval = defaultTimeout) async throws -> ServerInfo {
        let (data, http) = try await get(path: "serverinfo", secure: true, timeout: timeout)
        let info = try mapMalformed(http) { try ServerInfo.decode(data) }
        guard info.caracalProtocolVersion == CaracalProtocol.version else {
            throw NvHTTPError.incompatibleHost(hostVersion: info.caracalProtocolVersion,
                                               expected: CaracalProtocol.version)
        }
        return info
    }

    /// GET /launch: start the desktop. The caller supplies the host-side stream
    /// arguments. Returns the reply's fields, e.g. `gamesession` and GFE's
    /// `sessionUrl0`.
    @discardableResult
    public func launch(queryItems: [URLQueryItem]) async throws -> [String: String] {
        let (data, http) = try await get(path: "launch", secure: true, query: queryItems,
                                         timeout: Self.launchTimeout)
        return try mapMalformed(http) { try NvXMLElement.validatedFields(data) }
    }

    /// GET /resume: reattach to the running session. Same shape as `launch`.
    @discardableResult
    public func resume(queryItems: [URLQueryItem]) async throws -> [String: String] {
        let (data, http) = try await get(path: "resume", secure: true, query: queryItems,
                                         timeout: Self.launchTimeout)
        return try mapMalformed(http) { try NvXMLElement.validatedFields(data) }
    }

    /// GET /cancel: stop the desktop session and undo its launch commands.
    @discardableResult
    public func cancel() async throws -> [String: String] {
        let (data, http) = try await get(path: "cancel", secure: true,
                                         timeout: Self.launchTimeout)
        return try mapMalformed(http) { try NvXMLElement.validatedFields(data) }
    }

    /// GET /pair with caller-supplied query items. The pairing engine drives
    /// the multi-step handshake, so the status code is returned rather than
    /// thrown; only transport and parse failures throw.
    ///
    /// - Parameter timeout: Pass ``pinEntryTimeout`` for `getservercert`,
    ///   which the host answers only once the user has entered the PIN.
    public func pair(queryItems: [URLQueryItem], secure: Bool,
                     timeout: TimeInterval = defaultTimeout) async throws -> NvPairResponse {
        let (data, http) = try await get(path: "pair", secure: secure, query: queryItems,
                                         timeout: timeout)
        return try mapMalformed(http) { try NvPairResponse.decode(data) }
    }

    /// GET /unpair: drop the host's pairing record for this client.
    ///
    /// This is its own endpoint, not a `/pair` phrase. Sunshine's `/pair`
    /// handler recognizes only `getservercert` and `pairchallenge`; any other
    /// phrase falls through to a 404 and, worse, leaves the half-built session
    /// in its table, where it rejects the next pairing attempt as out of
    /// order. Returns the host's status code; callers unwinding a failure
    /// generally ignore it.
    @discardableResult
    public func unpair() async throws -> Int {
        let (_, http) = try await get(path: "unpair", secure: true)
        return http.statusCode
    }

    /// GET /jumpstart: ask a Caracal host for a jumpstart nonce.
    ///
    /// This uses TLS even before pairing. The signed file arriving in the
    /// host's USB port is what authorizes the pairing.
    public func jumpstartNonce(clientCertificatePEM: String,
                               timeout: TimeInterval = defaultTimeout) async throws
        -> JumpstartNonceReply {
        let (data, http) = try await get(path: "jumpstart", secure: true, query: [
            URLQueryItem(name: "clientcert",
                         value: PairingCrypto.hexEncode(Data(clientCertificatePEM.utf8)))
        ], timeout: timeout)
        return try mapMalformed(http) { try JumpstartNonceReply.decode(data) }
    }

    /// GET /jumpstart/status: what the host did with this client's jumpstart
    /// file, if it has seen one.
    ///
    /// This uses the same pre-pair TLS session as the nonce request.
    public func jumpstartStatus(clientCertificatePEM: String) async throws -> JumpstartStatusReply {
        let (data, http) = try await get(path: "jumpstart/status", secure: true, query: [
            URLQueryItem(name: "clientcert",
                         value: PairingCrypto.hexEncode(Data(clientCertificatePEM.utf8)))
        ])
        return try mapMalformed(http) { try JumpstartStatusReply.decode(data) }
    }

    /// GET /config: the Caracal host's settings schema, current values, and
    /// version token over the paired channel.
    public func hostConfig() async throws -> HostConfigDocument {
        let (data, http) = try await get(path: "config", secure: true,
                                         limit: ReplyLimit.settings)
        guard http.statusCode == 200 else {
            throw NvHTTPError.serverError(code: http.statusCode, message: nil)
        }
        return try mapMalformed(http) { try HostConfigDocument.decode(data) }
    }

    /// POST /config: write the dirty keys, carrying the version token the
    /// edits were based on. The three protocol outcomes return rather than
    /// throw, because each one is a state the Settings tab handles: 200
    /// written, 409 stale token, 400 rejected whole. Transport failures and
    /// any other status still throw.
    public func postHostConfig(body: Data) async throws -> HostConfigPostOutcome {
        let (data, http) = try await post(path: "config", body: body)
        switch http.statusCode {
        case 200:
            return .written(try mapMalformed(http) { try HostConfigWriteReply.decode(data) })
        case 409:
            return .stale
        case 400:
            return .rejected(HostConfigWriteRejection.decodeList(data))
        default:
            throw NvHTTPError.serverError(code: http.statusCode, message: nil)
        }
    }

    /// POST /restart: ask Caracal to restart through its own host lifecycle.
    ///
    /// The paired route answers before shutdown begins. Caracal then chooses
    /// the service-hosted or standalone restart path; the client never needs
    /// Windows credentials or a second management channel.
    public func restartHost() async throws {
        let (_, http) = try await post(path: "restart", body: Data("{}".utf8))
        guard http.statusCode == 200 else {
            throw NvHTTPError.serverError(code: http.statusCode, message: nil)
        }
    }

    // MARK: - Paired devices

    /// GET /pairing/clients: every device the Caracal host lets connect,
    /// paired with a PIN or through Jumpstart.
    public func pairedClients() async throws -> [PairedClient] {
        let (data, http) = try await get(path: "pairing/clients", secure: true)
        guard http.statusCode == 200 else {
            throw NvHTTPError.serverError(code: http.statusCode, message: nil)
        }
        return try mapMalformed(http) { try PairedClient.decodeList(data) }
    }

    /// POST /pairing/unpair: removes one device by the host's uuid for it. The
    /// host rebuilds its trust chain, so that certificate stops working at
    /// once, this client's own included.
    public func unpairClient(uuid: String) async throws {
        try await pairingPost(path: "pairing/unpair", fields: ["uuid": uuid],
                              droppedConnectionMeansUnsupported: false)
    }

    /// POST /pairing/rename: gives a device a new name. The host trims it and
    /// refuses an empty or over-long one with its reason, as
    /// ``PairedClientError/refused(_:)``. A host from before Caracal 2.4.0
    /// has no such route, which arrives as ``PairedClientError/unsupported``.
    public func renameClient(uuid: String, name: String) async throws {
        try await pairingPost(path: "pairing/rename", fields: ["uuid": uuid, "name": name],
                              droppedConnectionMeansUnsupported: true)
    }

    /// Removes the entry whose certificate hashes to `fingerprint`, found in
    /// ``pairedClients()``. False when there is no such entry, which leaves
    /// the host exactly as a removal would have.
    @discardableResult
    public func unpairClient(withFingerprint fingerprint: String) async throws -> Bool {
        let clients = try await pairedClients()
        guard let entry = clients.first(where: { $0.isClient(withFingerprint: fingerprint) }) else {
            return false
        }
        try await unpairClient(uuid: entry.uuid)
        return true
    }

    /// Takes this client off the host's list, so the host stops trusting this
    /// Mac. False when there was nothing to take off, or no certificate to
    /// find it by.
    @discardableResult
    public func unpairThisClient() async throws -> Bool {
        guard let fingerprint = ownCertificateFingerprint() else { return false }
        return try await unpairClient(withFingerprint: fingerprint)
    }

    /// SHA-256 over this client's certificate DER, lowercase hex: the form
    /// `GET /pairing/clients` names every device's certificate in, so it is
    /// how this client picks itself out of that list. Nil with no credentials.
    public func ownCertificateFingerprint() -> String? {
        guard let credentials, let identity = try? credentials.clientIdentity() else {
            return nil
        }
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
              let certificate else { return nil }
        let der = SecCertificateCopyData(certificate) as Data
        return PairingCrypto.hexEncode(Data(SHA256.hash(data: der)))
    }

    /// A paired-channel write that answers `{ "status", "error" }`.
    ///
    /// An older Caracal registers no default POST handler and closes the
    /// connection on a route it does not know. For a route that has always
    /// existed that is a network failure; for a new one it is the version
    /// answer, and `droppedConnectionMeansUnsupported` says which.
    private func pairingPost(path: String, fields: [String: String],
                             droppedConnectionMeansUnsupported: Bool) async throws {
        let body = try JSONSerialization.data(withJSONObject: fields)
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await post(path: path, body: body)
        } catch NvHTTPError.unreachable where droppedConnectionMeansUnsupported {
            throw PairedClientError.unsupported
        }
        if (200 ..< 300).contains(http.statusCode) { return }
        struct Reply: Decodable { var error: String? }
        if let message = (try? JSONDecoder().decode(Reply.self, from: data))?.error,
           !message.isEmpty {
            throw PairedClientError.refused(message)
        }
        throw NvHTTPError.serverError(code: http.statusCode, message: nil)
    }

    // MARK: - Universal Clipboard

    /// POST /clipboard/text: hand this Mac's newest copied text to the host.
    ///
    /// The host answers only once its clipboard thread has applied the text to
    /// Windows, so the receipt is the apply acknowledgement a waiting paste is
    /// blocked on. It is not a fire-and-forget upload.
    public func uploadClipboardText(_ text: String) async throws -> ClipboardUploadReceipt {
        guard ClipboardText.isRepresentableInUTF16(text) else {
            throw ClipboardTransportError.invalidPayload
        }
        let body = try JSONEncoder().encode(ClipboardUploadBody(text: text))
        let (data, http) = try await clipboardPost(path: ClipboardProtocol.uploadPath,
                                                   body: body,
                                                   timeout: ClipboardProtocol.uploadTimeout)
        try Self.mapClipboardStatus(http.statusCode)
        guard let receipt = try? JSONDecoder().decode(ClipboardUploadReceipt.self, from: data) else {
            throw ClipboardTransportError.invalidPayload
        }
        return receipt
    }

    /// POST /clipboard/text with a file payload: tell the host that a file
    /// Crate has already delivered into the session is now the clipboard.
    ///
    /// The bytes moved over Crate's own routes; this only names the result, so
    /// the clipboard's long poll never carries a file.
    public func uploadClipboardFile(_ body: ClipboardUploadBody) async throws -> ClipboardUploadReceipt {
        let encoded = try JSONEncoder().encode(body)
        let (data, http) = try await clipboardPost(path: ClipboardProtocol.uploadPath,
                                                   body: encoded,
                                                   timeout: ClipboardProtocol.uploadTimeout)
        try Self.mapClipboardStatus(http.statusCode)
        guard let receipt = try? JSONDecoder().decode(ClipboardUploadReceipt.self, from: data) else {
            throw ClipboardTransportError.invalidPayload
        }
        return receipt
    }

    /// GET /clipboard/events: wait for the host to publish something newer than
    /// `after`.
    ///
    /// One request stays open for the host's poll window. A 204 means the
    /// window closed with nothing published, which is an ordinary answer and
    /// not a failure: ask again.
    public func clipboardEvents(after sequence: UInt64) async throws -> ClipboardEvent {
        let (data, http) = try await clipboardGet(
            path: ClipboardProtocol.eventsPath,
            query: [URLQueryItem(name: "after", value: String(sequence))],
            timeout: ClipboardProtocol.longPollTimeout)
        if http.statusCode == 204 { return .idle }
        try Self.mapClipboardStatus(http.statusCode)
        return try ClipboardEventBody.decode(data)
    }

    /// PUT /clipboard/blob: one representation of a rich copy, whole.
    ///
    /// The host keeps it for the stream and answers with the id the item that
    /// follows names it by. No ranges: a representation is bounded by
    /// ``ClipboardProtocol/maxRichBytes``, so one request carries it.
    public func putClipboardBlob(uti: String, bytes: Data) async throws -> String {
        let (data, http) = try await clipboardBlobRequest(
            method: "PUT", body: bytes, query: [URLQueryItem(name: "uti", value: uti)])
        try Self.mapClipboardStatus(http.statusCode)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty,
              (object["size"] as? NSNumber)?.intValue == bytes.count else {
            throw ClipboardTransportError.invalidPayload
        }
        return id
    }

    /// GET /clipboard/blob: one representation of a rich copy made on the host.
    ///
    /// Refused unless every declared byte arrived: a short image is not one an
    /// application can open.
    public func getClipboardBlob(id: String, byteCount: UInt64) async throws -> Data {
        let (data, http) = try await clipboardBlobRequest(
            method: "GET", body: nil, query: [URLQueryItem(name: "id", value: id)],
            limit: Int(min(byteCount, UInt64(ClipboardProtocol.maxRichBytes))))
        try Self.mapClipboardStatus(http.statusCode)
        guard UInt64(data.count) == byteCount else {
            throw ClipboardTransportError.invalidPayload
        }
        return data
    }

    /// The blob routes, on the bulk session so an image never queues behind
    /// the long poll or the other way round.
    private func clipboardBlobRequest(
        method: String, body: Data?, query: [URLQueryItem], limit: Int = ReplyLimit.standard
    ) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.urlHost(address.host)
        components.port = Int(address.httpsPort)
        components.path = "/" + ClipboardProtocol.blobPath
        components.queryItems = query + [
            URLQueryItem(name: "uniqueid", value: Self.uniqueID),
            URLQueryItem(name: "uuid", value: Self.requestUUID())
        ]
        guard let url = components.url else {
            throw ClipboardTransportError.unreachable
        }
        var request = URLRequest(url: url, timeoutInterval: ClipboardProtocol.blobTimeout)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await transport.bulkSession.reply(to: request, limit: limit)
            guard let http = response as? HTTPURLResponse else {
                throw ClipboardTransportError.unreachable
            }
            return (data, http)
        } catch let error as ClipboardTransportError {
            throw error
        } catch {
            throw Self.clipboardFailure(error)
        }
    }

    /// The clipboard routes answer with their own status vocabulary, which the
    /// coordinator acts on differently: one of these means stop, the rest mean
    /// retry.
    private static func mapClipboardStatus(_ code: Int) throws {
        switch code {
        case 200, 204: return
        case 400: throw ClipboardTransportError.invalidPayload
        case 401: throw ClipboardTransportError.unpaired
        case 403: throw ClipboardTransportError.notStreamOwner
        case 409: throw ClipboardTransportError.noActiveSession
        default: throw ClipboardTransportError.serverError(code: code)
        }
    }

    private func clipboardGet(path: String, query: [URLQueryItem],
                              timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await get(path: path, secure: true, query: query, timeout: timeout,
                                 limit: ReplyLimit.clipboardEvent)
        } catch {
            throw Self.clipboardFailure(error)
        }
    }

    private func clipboardPost(path: String, body: Data,
                               timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await post(path: path, body: body, timeout: timeout)
        } catch {
            throw Self.clipboardFailure(error)
        }
    }

    /// Separates "the session ended and cancelled this request" from "the host
    /// did not answer".
    ///
    /// URLSession reports a cancelled task as `URLError.cancelled`, not as
    /// `CancellationError`, so the task's own flag is what tells them apart. A
    /// cancellation must not be retried; an unreachable host must.
    private static func clipboardFailure(_ error: any Error) -> any Error {
        if Task.isCancelled { return CancellationError() }
        if error is CancellationError { return error }
        // The host answered, with something that can't be the item it named.
        if error is ReplyTooLarge { return ClipboardTransportError.invalidPayload }
        if case NvHTTPError.replyTooLarge = error { return ClipboardTransportError.invalidPayload }
        return ClipboardTransportError.unreachable
    }

    // MARK: - Caracal Crate

    /// POST /crate/offer for a folder: one request declaring every entry.
    ///
    /// One request rather than one per file, because a set is accepted whole or
    /// refused whole — a folder arriving with files missing that nobody can name
    /// is worse than one that never arrived, and N requests could only ever fail
    /// half way.
    public func crateOfferSet(name: String,
                              entries: [(path: String, size: UInt64, isDirectory: Bool)]) async throws -> CrateOffer {
        let listed: [[String: Any]] = entries.map { entry in
            entry.isDirectory
                ? ["path": entry.path, "directory": true]
                : ["path": entry.path, "size": entry.size]
        }
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "entries": listed])
        let (data, http) = try await crateRequest(method: "POST", path: CrateProtocol.offerPath,
                                                  body: body, contentType: "application/json",
                                                  timeout: NvHTTPClient.defaultTimeout,
                                                  limit: ReplyLimit.manifest(entries: entries.count))
        try Self.mapCrateOfferStatus(http.statusCode, data)
        return try CrateOffer.decode(data)
    }

    /// POST /crate/offer: tell the host a file is coming and get an id for it.
    ///
    /// The host creates the destination at full length before answering, so a
    /// disk that cannot hold the file fails here rather than at ninety percent.
    public func crateOffer(name: String, size: UInt64) async throws -> CrateOffer {
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "size": size])
        let (data, http) = try await crateRequest(method: "POST", path: CrateProtocol.offerPath,
                                                  body: body, contentType: "application/json",
                                                  timeout: NvHTTPClient.defaultTimeout)
        try Self.mapCrateOfferStatus(http.statusCode, data)
        return try CrateOffer.decode(data)
    }

    /// PUT /crate/blob: one range of a file going into the Windows session.
    ///
    /// Ranges may be sent in any order and from several tasks at once; the host
    /// writes each at its own offset.
    public func cratePut(id: String, offset: UInt64, bytes: Data) async throws {
        let (_, http) = try await crateRequest(
            method: "PUT", path: CrateProtocol.blobPath, body: bytes,
            contentType: "application/octet-stream",
            query: [URLQueryItem(name: "id", value: id),
                    URLQueryItem(name: "offset", value: String(offset))],
            timeout: CrateProtocol.rangeTimeout)
        try Self.mapCrateStatus(http.statusCode)
    }

    /// GET /crate/blob: one range of a file coming out of the Windows session.
    public func crateGet(id: String, offset: UInt64, length: Int) async throws -> Data {
        let (data, http) = try await crateRequest(
            method: "GET", path: CrateProtocol.blobPath, body: nil, contentType: nil,
            query: [URLQueryItem(name: "id", value: id),
                    URLQueryItem(name: "offset", value: String(offset)),
                    URLQueryItem(name: "length", value: String(length))],
            timeout: CrateProtocol.rangeTimeout, limit: length)
        try Self.mapCrateStatus(http.statusCode)
        return data
    }

    /// POST /crate/commit: finish a transfer into the session and verify it.
    ///
    /// The host hashes the whole file and compares. A mismatch is reported as
    /// ``CrateError/corrupted`` and the host deletes what it received, which is
    /// the right outcome: landing something subtly wrong where a person will
    /// open it later is worse than landing nothing.
    ///
    /// - Returns: the absolute path the file now has inside Windows.
    public func crateCommit(id: String, sha256: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "sha256": sha256])
        let (data, http) = try await crateRequest(method: "POST", path: CrateProtocol.commitPath,
                                                  body: body, contentType: "application/json",
                                                  timeout: CrateProtocol.commitTimeout)
        // A refused commit is very likely the hash, which is the one failure
        // worth naming separately: everything arrived and it is still wrong.
        if http.statusCode == 400 { throw CrateError.corrupted }
        try Self.mapCrateStatus(http.statusCode)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["path"] as? String else {
            throw CrateError.malformedResponse
        }
        return path
    }

    /// GET /crate/pull: which declared file the host now needs.
    ///
    /// Held open by the host until something on that side actually reads a
    /// lazily-declared file, so this is a long poll rather than a question.
    /// Nil means "nothing yet, ask again".
    ///
    /// It exists because the host cannot ask for anything: it is the server. A
    /// Mac-to-Windows copy declares a file and sends no bytes, so the read that
    /// eventually happens on Windows has to reach the Mac somehow, and this is
    /// the only direction a request can travel.
    public func cratePull() async throws -> String? {
        let (data, http) = try await crateRequest(
            method: "GET", path: CrateProtocol.pullPath, body: nil, contentType: nil,
            timeout: CrateProtocol.pullTimeout)
        if http.statusCode == 204 { return nil }
        try Self.mapCrateStatus(http.statusCode)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty else {
            throw CrateError.malformedResponse
        }
        return id
    }

    /// Like ``mapCrateStatus(_:)``, but for the two offer routes, where 409 is
    /// ambiguous.
    ///
    /// `require_crate_owner` answers 409 `no_active_session` when nothing is
    /// streaming; `crate_offer` answers 409 `offer_refused` when the set itself
    /// is too big. The status is identical and the meanings are opposite, so the
    /// body is the only thing that can tell them apart - and it was being thrown
    /// away, which is how "15447 entries, this pipe carries 12000" reached
    /// somebody as "stream ended or not the owner".
    static func mapCrateOfferStatus(_ code: Int, _ data: Data) throws {
        guard code == 409 else { return try mapCrateStatus(code) }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        throw (object?["error"] as? String) == "offer_refused"
            ? CrateError.offerRefused
            : CrateError.notStreaming
    }

    private static func mapCrateStatus(_ code: Int) throws {
        switch code {
        case 200, 204: return
        case 400: throw CrateError.refused
        case 401, 403: throw CrateError.notStreaming
        // Not "the file is missing" — Crate names files by transfer id, never
        // by path, so a 404 here is the *route* missing. That means a Caracal
        // older than this Serval, which is worth saying rather than logging a
        // generic transport failure and sending somebody after the network.
        case 404: throw CrateError.unsupportedByHost
        case 409: throw CrateError.notStreaming
        default: throw CrateError.transportFailed
        }
    }

    /// One line naming why a Crate request failed.
    ///
    /// Deliberately not the overlay's business. A person is told the file did
    /// not make it; this is for the session log, where "transport failed"
    /// alone is not enough to tell a refused connection from a timeout from a
    /// range cancelled because a sibling range died first.
    private static func logCrateFailure(_ method: String, _ path: String,
                                        _ query: [URLQueryItem], _ reason: String) {
        let range = query
            .filter { $0.name == "offset" || $0.name == "length" }
            .map { "\($0.name)=\($0.value ?? "")" }
            .joined(separator: " ")
        ServalLog.failure(.crate,
                          "\(method) /\(path)\(range.isEmpty ? "" : " " + range) failed: \(reason)")
    }

    private func crateRequest(method: String, path: String, body: Data?,
                              contentType: String?,
                              query: [URLQueryItem] = [],
                              timeout: TimeInterval,
                              limit: Int = ReplyLimit.standard) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.urlHost(address.host)
        components.port = Int(address.httpsPort)
        components.path = "/" + path
        components.queryItems = query + [
            URLQueryItem(name: "uniqueid", value: Self.uniqueID),
            URLQueryItem(name: "uuid", value: Self.requestUUID())
        ]
        guard let url = components.url else {
            throw CrateError.transportFailed
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await transport.bulkSession.reply(to: request, limit: limit)
            guard let http = response as? HTTPURLResponse else {
                Self.logCrateFailure(method, path, query, "answer was not HTTP")
                throw CrateError.malformedResponse
            }
            // Deliberately not recorded: a transcript of a file transfer would
            // be the file. Diagnostics carry direction, size, and outcome only.
            if !(200 ... 299).contains(http.statusCode) {
                Self.logCrateFailure(method, path, query, "status \(http.statusCode)")
            }
            return (data, http)
        } catch let error as CrateError {
            throw error
        } catch let error as ReplyTooLarge {
            Self.logCrateFailure(method, path, query, "answer passed \(error.limit) bytes")
            throw CrateError.malformedResponse
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // The operating system's own words, kept whole. A URLError's code
            // is the difference between "the PC hung up", "this timed out"
            // and "a sibling range failed and took this one with it", and
            // every one of those arrived here as the same bare enum before.
            let reason: String
            if let url = error as? URLError {
                reason = "URLError \(url.errorCode) \(url.localizedDescription)"
            } else {
                reason = "\(type(of: error)) \(error.localizedDescription)"
            }
            Self.logCrateFailure(method, path, query, reason)
            throw CrateError.transportFailed
        }
    }

    // MARK: - Transport

    private func post(path: String, body: Data,
                      timeout: TimeInterval = defaultTimeout) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.urlHost(address.host)
        components.port = Int(address.httpsPort)
        components.path = "/" + path
        components.queryItems = [
            URLQueryItem(name: "uniqueid", value: Self.uniqueID),
            URLQueryItem(name: "uuid", value: Self.requestUUID())
        ]
        guard let url = components.url else {
            throw NvHTTPError.unreachable(underlying: URLError(.badURL))
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let (data, response) = try await transport.session.reply(to: request,
                                                                     limit: ReplyLimit.standard)
            guard let http = response as? HTTPURLResponse else {
                throw NvHTTPError.malformedResponse
            }
            recorder?.record(request: url, status: http.statusCode, body: data, failure: nil)
            return (data, http)
        } catch let error as NvHTTPError {
            throw error
        } catch {
            let failure = transportFailure(error)
            recorder?.record(request: url, status: nil, body: nil, failure: String(describing: failure))
            throw failure
        }
    }

    private func get(path: String, secure: Bool,
                     query: [URLQueryItem] = [],
                     timeout: TimeInterval = defaultTimeout,
                     limit: Int = ReplyLimit.standard) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.urlHost(address.host)
        components.port = Int(address.httpsPort)
        components.path = "/" + path
        components.queryItems = [
            URLQueryItem(name: "uniqueid", value: Self.uniqueID),
            URLQueryItem(name: "uuid", value: Self.requestUUID())
        ] + query
        guard let url = components.url else {
            throw NvHTTPError.unreachable(underlying: URLError(.badURL))
        }
        do {
            let (data, response) = try await transport.session.reply(
                to: URLRequest(url: url, timeoutInterval: timeout), limit: limit
            )
            guard let http = response as? HTTPURLResponse else {
                throw NvHTTPError.malformedResponse
            }
            recorder?.record(request: url, status: http.statusCode, body: data, failure: nil)
            return (data, http)
        } catch let error as NvHTTPError {
            throw error
        } catch {
            let failure = transportFailure(error)
            recorder?.record(request: url, status: nil, body: nil, failure: String(describing: failure))
            throw failure
        }
    }

    /// Names the failure a request died of.
    ///
    /// A refused pin and a cancelled request are the same `NSURLErrorCancelled`
    /// to URLSession, so the delegate's own record of having refused one is what
    /// separates them. Checked first: once this session has rejected a
    /// certificate, no request over it can succeed, and reporting that as
    /// "unreachable" sends somebody to look at a host that is serving fine.
    private func transportFailure(_ error: any Error) -> NvHTTPError {
        if transport.didRejectPin { return .certificateRejected }
        if let error = error as? ReplyTooLarge { return .replyTooLarge(limit: error.limit) }
        return .unreachable(underlying: Self.withoutRequestURL(error))
    }

    /// The same failure, minus the request it came from.
    ///
    /// URLSession puts the whole URL in `userInfo`, more than once, and the
    /// query on `/launch` and `/resume` holds the stream key. These errors end
    /// up in the logs, so only the code, the sentence and the socket's own
    /// error numbers are copied across. The result still casts to `URLError`.
    private static func withoutRequestURL(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        let original = error as NSError
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: original.localizedDescription]
        for key in ["_kCFStreamErrorDomainKey", "_kCFStreamErrorCodeKey"] {
            userInfo[key] = original.userInfo[key] as? Int
        }
        return NSError(domain: original.domain, code: original.code, userInfo: userInfo)
    }

    /// A fresh per-request nonce, in moonlight's format: the raw 16 bytes as
    /// 32 lowercase hex characters (`QUuid::toRfc4122().toHex()`), not
    /// Foundation's dashed 36-character form. Sunshine ignores the parameter
    /// entirely; GFE is the reason to send what the other clients send.
    static func requestUUID() -> String {
        withUnsafeBytes(of: UUID().uuid) { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Bracket a bare IPv6 literal for use in a URL.
    ///
    /// `URLComponents` returns nil for a URL whose host is an unbracketed IPv6
    /// address, so without this every IPv6 host fails as
    /// `unreachable(URLError.badURL)`. Addresses arrive unbracketed from both
    /// sources that produce them: `HostAddressParser` strips the brackets the
    /// user typed, and `NWEndpoint.Host` never has them. A link-local zone id
    /// needs no handling here; the `host` setter escapes the `%` itself.
    static func urlHost(_ host: String) -> String {
        guard host.contains(":"), !host.hasPrefix("[") else { return host }
        return "[\(host)]"
    }

    /// An unparseable body on an HTTP error status is the server failing, not
    /// the payload: report the HTTP code instead of `malformedResponse`.
    private func mapMalformed<T>(_ http: HTTPURLResponse, _ decode: () throws -> T) throws -> T {
        do {
            return try decode()
        } catch NvHTTPError.malformedResponse where http.statusCode != 200 {
            throw NvHTTPError.serverError(code: http.statusCode, message: nil)
        }
    }
}

/// The pinned-certificate check, kept out of the delegate so tests can drive
/// it without a live TLS handshake.
enum NvHTTPPinning {
    /// Whether the leaf of `trust` is byte for byte the certificate pinned at
    /// pairing.
    ///
    /// GameStream hosts serve a self-signed certificate that chains to no
    /// system root, so this comparison is the entire trust decision for every
    /// HTTPS call: serverinfo and launch with the stream keys in its
    /// query string. Anything weaker accepts any certificate on the LAN.
    static func trust(_ trust: SecTrust, matches pinnedServerCertDER: Data) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return false
        }
        return SecCertificateCopyData(leaf) as Data == pinnedServerCertDER
    }
}

/// Owns the URLSession so it can be invalidated.
///
/// A session keeps a strong reference to its delegate until it is invalidated
/// or the process exits, so a session built here and simply dropped would leak
/// the delegate, its operation queue, and a thread every time an
/// `NvHTTPClient` goes out of scope. Pairing alone builds two. `NvHTTPClient`
/// is a struct, so copies share this box and the last release invalidates.
/// A session handed in by a caller (tests) is borrowed, never invalidated.
private final class NvHTTPTransport: Sendable {
    let session: URLSession
    /// Bulk byte ranges, on connections of their own, created lazily so status
    /// polling never allocates an unused URLSession.
    ///
    /// Without it a transfer can stick: the clipboard holds a **forty second**
    /// long poll open on the ordinary session, and four concurrent ranges queue
    /// behind it in the same per-host connection pool. The requests are issued
    /// and never reach the wire — the host logs no range request at all, while
    /// the Mac sits waiting on URLSession.
    ///
    /// A separate session is a separate pool, so a transfer cannot be starved
    /// by a poll that is *designed* to sit there, and cannot starve it back.
    var bulkSession: URLSession {
        bulkSessionStorage.withLock { existing in
            if let existing { return existing }
            let bulk = URLSessionConfiguration.ephemeral
            bulk.urlCache = nil
            bulk.requestCachePolicy = .reloadIgnoringLocalCacheData
            bulk.httpMaximumConnectionsPerHost = max(8, CrateProtocol.concurrentRanges * 2)
            let created = URLSession(configuration: bulk, delegate: pinningDelegate, delegateQueue: nil)
            existing = created
            return created
        }
    }
    var existingBulkSession: URLSession? {
        bulkSessionStorage.withLock { $0 }
    }
    private let bulkSessionStorage: Mutex<URLSession?>
    private let owned: Bool
    /// Kept so a failed request can ask whether the pin was what refused it,
    /// and to construct `bulkSession` lazily when needed.
    /// nil for a borrowed session, which has whatever delegate the caller gave.
    private let pinningDelegate: NvHTTPTransportDelegate?

    /// Whether this transport's delegate refused a certificate for not matching
    /// the pin, at any point in this session's life.
    var didRejectPin: Bool { pinningDelegate?.didRejectPin ?? false }

    init(borrowing session: URLSession) {
        self.session = session
        self.bulkSessionStorage = Mutex(session)
        self.owned = false
        self.pinningDelegate = nil
    }

    init(credentials: (any TLSCredentialProviding)?, pinnedServerCertDER: Data?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = NvHTTPTransportDelegate(credentials: credentials,
                                               pinnedServerCertDER: pinnedServerCertDER)
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        self.bulkSessionStorage = Mutex(nil)
        self.owned = true
        self.pinningDelegate = delegate
    }

    deinit {
        if owned {
            session.finishTasksAndInvalidate()
            if let bulk = bulkSessionStorage.withLock({ $0 }), bulk !== session {
                bulk.finishTasksAndInvalidate()
            }
        }
    }
}

/// Session delegate answering the two TLS challenges GameStream needs:
/// trust the pinned self-signed host certificate, and present the client
/// identity minted at pairing. It also refuses redirects. Sendable: final, immutable Sendable stored
/// properties, NSObject superclass.
private final class NvHTTPTransportDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let credentials: (any TLSCredentialProviding)?
    private let pinnedServerCertDER: Data?

    /// Set when this delegate has refused a server certificate for not matching
    /// the pin.
    ///
    /// Cancelling the challenge is the only way to refuse one, and URLSession
    /// reports that as `NSURLErrorCancelled`, which is also what a probe
    /// cancelled by a lost race reports. Nothing in the error distinguishes
    /// them, so the refusal has to be remembered here for
    /// ``NvHTTPClient`` to name the condition.
    private let rejectedPin = OSAllocatedUnfairLock(initialState: false)

    /// Whether this delegate refused a certificate. Read after a request fails.
    var didRejectPin: Bool { rejectedPin.withLock { $0 } }

    init(credentials: (any TLSCredentialProviding)?, pinnedServerCertDER: Data?) {
        self.credentials = credentials
        self.pinnedServerCertDER = pinnedServerCertDER
    }

    // Server trust arrives as a session-level challenge, the client
    // certificate request as a task-level one; route both to one handler.
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handle(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handle(challenge)
    }

    /// Caracal sends no redirects, and a 307 or 308 would repeat an upload to
    /// whatever address it named. The 3xx itself is handed back as the reply.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    private func handle(_ challenge: URLAuthenticationChallenge)
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust else {
                return (.performDefaultHandling, nil)
            }
            // Pairing starts before a pin exists. The PIN transcript proves
            // the host certificate, then every later request pins it.
            guard let pinnedServerCertDER else {
                return (.useCredential, URLCredential(trust: trust))
            }
            guard NvHTTPPinning.trust(trust, matches: pinnedServerCertDER) else {
                rejectedPin.withLock { $0 = true }
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))

        case NSURLAuthenticationMethodClientCertificate:
            guard let credentials, let identity = try? credentials.clientIdentity() else {
                return (.performDefaultHandling, nil)
            }
            return (.useCredential, URLCredential(identity: identity, certificates: nil,
                                                  persistence: .forSession))

        default:
            return (.performDefaultHandling, nil)
        }
    }
}

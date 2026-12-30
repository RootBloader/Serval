import Foundation
import Network
import Security
import Synchronization
import Testing
@testable import MoonlightCore

/// A TLS host on 127.0.0.1, so a test runs the client's own two sessions, its
/// pin and its delegate, which a stubbed `URLSession` leaves out.
final class LoopbackHost: Sendable {
    struct Reply: Sendable {
        enum Body: Sendable {
            /// Sent whole, with its real Content-Length.
            case sized(Data)
            /// Sent whole with no Content-Length; closing the connection ends it.
            case unsized(Data)
            /// A Content-Length with one byte behind it. URLSession reports
            /// nothing about a reply until its body starts.
            case promised(Int)
            /// No Content-Length, and never finishes.
            case endless
        }

        var status = 200
        var location: String?
        var body: Body = .sized(Data())
    }

    typealias Handler = @Sendable (_ path: String) -> Reply

    /// Every request line's target, path and query together.
    let requests = Mutex<[String]>([])
    /// The certificate the last client presented, when one was asked for.
    let clientCertificate = Mutex<Data?>(nil)

    let certificateDER: Data
    let port: UInt16
    var address: HostAddress { HostAddress(host: "127.0.0.1", httpPort: port) }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-host")

    init(asksForClientCertificate: Bool = false, _ handler: @escaping Handler) async throws {
        let identity = try TestIdentity.host.get()
        certificateDER = identity.certificateDER

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(options, try #require(sec_identity_create(identity.secIdentity)))
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let presented = Mutex<Data?>(nil)
        let seen = Box(presented)
        if asksForClientCertificate {
            sec_protocol_options_set_peer_authentication_required(options, true)
            sec_protocol_options_set_verify_block(options, { _, trust, complete in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue())
                let leaf = (chain as? [SecCertificate])?.first
                seen.value.withLock { $0 = leaf.map { SecCertificateCopyData($0) as Data } }
                complete(true)
            }, queue)
        }

        let listener = try NWListener(using: parameters)
        self.listener = listener
        let queue = queue
        let connections = Box(Mutex<(@Sendable (NWConnection) -> Void)?>(nil))
        listener.newConnectionHandler = { connection in
            connections.value.withLock { $0 }?(connection)
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let pending = Box(Mutex<CheckedContinuation<UInt16, any Error>?>(continuation))
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let port = listener.port?.rawValue ?? 0
                    pending.value.withLock { $0.take() }?.resume(returning: port)
                case .failed(let error):
                    pending.value.withLock { $0.take() }?.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        connections.value.withLock {
            $0 = { [weak self] connection in
                connection.start(queue: queue)
                self?.serve(connection, seen: seen, received: Data(), handler)
            }
        }
    }

    deinit { listener.cancel() }

    private final class Box<Value: ~Copyable & Sendable>: Sendable {
        let value: Value
        init(_ value: consuming Value) { self.value = value }
    }

    /// Reads one request, answers it and closes, as Caracal's JSON routes do.
    private func serve(_ connection: NWConnection, seen: Box<Mutex<Data?>>,
                       received: Data, _ handler: @escaping Handler) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self, error == nil else { return connection.cancel() }
            var received = received
            received.append(data ?? Data())
            guard let head = received.firstRange(of: Data("\r\n\r\n".utf8)) else {
                return done ? connection.cancel()
                    : self.serve(connection, seen: seen, received: received, handler)
            }
            let lines = String(decoding: received[..<head.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n")
            let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard received.count - head.upperBound >= length else {
                return self.serve(connection, seen: seen, received: received, handler)
            }
            let target = String(lines[0].split(separator: " ")[1])
            self.requests.withLock { $0.append(target) }
            let certificate = seen.value.withLock { $0 }
            self.clientCertificate.withLock { $0 = certificate }
            self.send(handler(String(target.prefix { $0 != "?" })), on: connection)
        }
    }

    private func send(_ reply: Reply, on connection: NWConnection) {
        // URLSession holds a reply back to guess its type unless it is told one.
        var head = "HTTP/1.1 \(reply.status) Reply\r\nConnection: close\r\n"
            + "Content-Type: application/json\r\n"
        if let location = reply.location { head += "Location: \(location)\r\n" }
        var body = Data()
        var next: @Sendable () -> Void = { connection.cancel() }
        switch reply.body {
        case .sized(let data):
            head += "Content-Length: \(data.count)\r\n"
            body = data
        case .unsized(let data):
            body = data
        case .promised(let count):
            head += "Content-Length: \(count)\r\n"
            body = Data(count: 1)
            next = {}
        case .endless:
            next = { Self.sendForever(on: connection) }
        }
        connection.send(content: Data((head + "\r\n").utf8) + body,
                        completion: .contentProcessed { [next] _ in next() })
    }

    private static func sendForever(on connection: NWConnection) {
        connection.send(content: Data(count: 64 * 1024), completion: .contentProcessed { error in
            // The client hanging up is what ends this.
            if error != nil { connection.cancel() } else { sendForever(on: connection) }
        })
    }
}

/// A certificate and key held in memory, for either end of a test connection.
struct TestIdentity: TLSCredentialProviding, @unchecked Sendable {
    let certificateDER: Data
    let secIdentity: SecIdentity

    /// Minted once each: RSA key generation is the slow part of these tests.
    static let host = Result { try TestIdentity() }
    static let client = Result { try TestIdentity() }

    func clientIdentity() throws -> SecIdentity { secIdentity }

    private init() throws {
        let store = MemoryStore()
        _ = try ClientIdentity.loadOrCreate(store: store)
        let stored = try #require(try store.load())
        let certificate = try #require(SecCertificateCreateWithData(nil, stored.certificateDER as CFData))
        let key = try #require(SecKeyCreateWithData(stored.privateKeyDER as CFData, [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ] as CFDictionary, nil))
        certificateDER = stored.certificateDER
        secIdentity = try #require(SecIdentityCreate(nil, certificate, key))
    }

    private final class MemoryStore: IdentityStore {
        private let identity = Mutex<StoredIdentity?>(nil)
        func load() throws -> StoredIdentity? { identity.withLock { $0 } }
        func save(_ identity: StoredIdentity) throws { self.identity.withLock { $0 = identity } }
    }
}

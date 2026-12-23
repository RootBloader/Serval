import CMoonlight
import Foundation
import Network
import Synchronization

/// A host seen on the network, before any serverinfo exchange.
public struct DiscoveredHost: Sendable, Hashable {
    /// Advertised service name.
    public var name: String
    /// Address or hostname the host answers on. IPv4 whenever the host has one,
    /// which is what keeps a dual-stack PC from being recorded at an address
    /// its firewall drops.
    public var host: String
    /// A global unicast IPv6 address for the same machine, when it has one.
    ///
    /// One value carrying both families rather than two `DiscoveredHost`s.
    /// `HostStore.matchIndex` matches on `identifying`, which only contains
    /// `ipv6` once something has written it, so a second entry for the v6
    /// address would fail to match and create a duplicate record for a machine
    /// that already has one.
    public var ipv6: String?
    /// Fixed Caracal API port. Unreachable advertisements use zero because no
    /// endpoint was resolved.
    public var port: UInt16
    /// The host's serverinfo uuid. Bonjour advertisements do not carry it, so
    /// discovery leaves it nil; callers that have already talked to the host
    /// (the HTTP client) set it before handing the value to `HostStore.merge`,
    /// which prefers it over address matching.
    public var hostUUID: String?

    /// Whether anything managed to open a socket to the advertised service.
    ///
    /// False means Bonjour carried the advertisement but every connection to it
    /// stalled or failed. That is a real state a LAN produces: with client (AP)
    /// isolation switched on, multicast still floods, so the mDNS advertisement
    /// arrives intact while no unicast packet reaches the host. A host firewall
    /// scoped to the wrong network profile looks the same from here.
    ///
    /// It used to be reported as nothing at all — an unreachable advertisement
    /// was dropped on the floor and the machine simply had no row, which reads
    /// as "Serval cannot see Sunshine" when the advertisement is arriving fine.
    /// Discovery reports it now and lets the UI say which of the two it is.
    ///
    /// An unreachable advertisement carries whatever the failed connection knew,
    /// which is usually only the advertised name: `host` is empty and `port` is
    /// zero unless the connection got far enough to resolve them. Nothing builds
    /// a `HostRecord` from one of these — see `HostStore.merge`.
    public var reachable: Bool

    public init(name: String, host: String, ipv6: String? = nil,
                port: UInt16,
                hostUUID: String? = nil, reachable: Bool = true) {
        self.name = name
        self.host = host
        self.ipv6 = ipv6
        // The initializer still accepts the advertised value so old callers
        // and persisted test fixtures migrate at the boundary. Reachable
        // Caracal v1 hosts always use the fixed API port.
        self.port = reachable ? CaracalProtocol.apiPort : 0
        self.hostUUID = hostUUID
        self.reachable = reachable
    }
}

/// Bonjour browser for Caracal v1. Browsing runs only between `start()`
/// and `stop()`; there are no timers and no rescans. Callers browse while
/// their UI is frontmost and stop when it is not.
public final class HostDiscovery: Sendable {
    private struct Browse {
        /// Bumped on every `start()`. A stream that ends after a newer browse
        /// has replaced it must not cancel the newer one, so teardown requests
        /// carry the generation they mean.
        var generation: UInt64 = 0
        var browser: NWBrowser?
        var continuation: AsyncStream<[DiscoveredHost]>.Continuation?
        var resolver: ServiceResolver?

        func cancel() {
            browser?.cancel()
            resolver?.cancelAll()
            continuation?.finish()
        }
    }

    private let browse = Mutex(Browse())
    private let queue = DispatchQueue(label: "serval.host-discovery")

    public init() {}

    /// The address if it is a global unicast IPv6 one, otherwise nil.
    ///
    /// Rejects link-local `fe80::/10`, site-local `fec0::/10`, unique local
    /// `fc00::/7`, 6to4 `2002::/16` and Teredo `2001::/32`, plus loopback and
    /// the unspecified address. Anything that is not IPv6 at all is rejected
    /// too, so this doubles as the family test.
    /// A global unicast IPv6 address for the machine answering at `address`,
    /// found by asking the resolver rather than by opening a connection.
    ///
    /// Connecting to a Bonjour service and reading back what it connected to
    /// gives whichever address the stack picked, and on a LAN that is the
    /// link-local one: measured against a real host, the v6 connection went out
    /// from `fe80::...%en10` and arrived at the host's link-local. Link-local
    /// is correctly rejected, since its zone index names an interface on *this*
    /// Mac and a stored `%en10` means nothing once the Mac is on Wi-Fi, so the
    /// address that was wanted would never get recorded at all.
    ///
    /// So this asks the other way round: reverse the address that does answer
    /// to a name, then ask for that name's AAAA records and take the first
    /// global one. Both steps go through mDNS on a LAN and neither needs the
    /// host to be listening on IPv6 for the lookup itself to work.
    ///
    /// Blocking, and called from discovery's own queue. Never from the main
    /// thread.
    static func globalIPv6(forHostAt address: String) -> String? {
        guard let name = hostname(for: address) else { return nil }
        return globalIPv6(forName: name)
    }

    /// The name the resolver has for an address, with `.local` appended when it
    /// comes back bare, which is how mDNS answers a reverse lookup on a LAN.
    private static func hostname(for address: String) -> String? {
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC,
                             ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var resolved: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &resolved) == 0, let first = resolved else {
            return nil
        }
        defer { freeaddrinfo(resolved) }

        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen,
                          &buffer, socklen_t(buffer.count), nil, 0, NI_NAMEREQD) == 0 else {
            return nil
        }
        let name = decodeCString(buffer)
        guard !name.isEmpty, name != address else { return nil }
        return name.contains(".") ? name : name + ".local"
    }

    /// The first global unicast IPv6 address a name resolves to.
    private static func globalIPv6(forName name: String) -> String? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET6, ai_socktype: SOCK_STREAM,
                             ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var resolved: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &resolved) == 0 else { return nil }
        defer { freeaddrinfo(resolved) }

        var entry = resolved
        while let current = entry {
            defer { entry = current.pointee.ai_next }
            guard current.pointee.ai_family == AF_INET6 else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen,
                              &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            // A zone index arrives on link-local answers and is dropped with
            // them by the filter below.
            if let global = globalUnicastIPv6(decodeCString(text)) {
                return global
            }
        }
        return nil
    }

    private static func decodeCString(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func globalUnicastIPv6(_ address: String) -> String? {
        guard address.contains(":") else { return nil }
        // A zone index belongs to a link-local address, which is already
        // rejected below; strip it before comparing prefixes so a stray one
        // cannot smuggle an address past the check.
        let bare = String(address.prefix { $0 != "%" }).lowercased()
        guard bare != "::1", bare != "::" else { return nil }

        let groups = bare.split(separator: ":", omittingEmptySubsequences: false)
        guard let first = groups.first, let leading = UInt16(first, radix: 16) else { return nil }

        // fe80::/10 and fec0::/10.
        if leading & 0xFFC0 == 0xFE80 || leading & 0xFFC0 == 0xFEC0 { return nil }
        // fc00::/7.
        if leading & 0xFE00 == 0xFC00 { return nil }
        // 2002::/16, 6to4.
        if leading == 0x2002 { return nil }
        // 2001::/32, Teredo. Only 2001:0000::/32, not the whole 2001::/16,
        // which holds ordinary global addresses.
        if leading == 0x2001, groups.count > 1, groups[1].isEmpty || UInt16(groups[1], radix: 16) == 0 {
            return nil
        }
        // 2000::/3 is the range IANA has actually allocated as global unicast.
        guard leading & 0xE000 == 0x2000 else { return nil }
        return address
    }

    // There is deliberately no STUN lookup here for the public IPv4 address
    // this Mac exits through. That is only the host's address while the Mac is
    // sitting on the host's LAN with no tunnel, and the failure is silent and
    // durable: a VPN answering the STUN request would record a paired PC at the
    // VPN's exit node, and every later attempt to reach it from outside would
    // aim there. Bonjour proves the two machines share a LAN; it says nothing
    // about which path this client's own packets take to the internet.
    //
    // The host is the only party that knows the address its ports are mapped
    // at, so it answers with one: Caracal fills `external_ip` from the
    // gateway's UPnP IGD and serves it as serverinfo's `ExternalIP`, which
    // `HostRecord.absorb(serverInfo:)` records.

    deinit {
        stop()
    }

    /// Starts browsing and returns a stream that yields the full result set
    /// whenever it changes. Calling `start()` again tears down the previous
    /// browse first; its stream finishes.
    public func start() -> AsyncStream<[DiscoveredHost]> {
        let (stream, continuation) = AsyncStream<[DiscoveredHost]>.makeStream()
        let browser = NWBrowser(
            for: .bonjour(type: CaracalProtocol.bonjourServiceType, domain: nil),
            using: NWParameters()
        )
        let resolver = ServiceResolver(queue: queue)

        browser.browseResultsChangedHandler = { results, _ in
            resolver.resolve(results) { hosts in
                continuation.yield(hosts)
            }
        }
        browser.stateUpdateHandler = { state in
            if case .failed = state {
                continuation.finish()
            }
        }

        // Install and evict in one critical section: two concurrent start()
        // calls that each stopped-then-stored would leave one browser with
        // nothing referencing it, uncancellable for the life of the process,
        // and its consumer waiting on a stream nobody will ever finish.
        let (generation, previous) = browse.withLock { state -> (UInt64, Browse) in
            let previous = state
            state = Browse(generation: previous.generation + 1,
                           browser: browser,
                           continuation: continuation,
                           resolver: resolver)
            return (state.generation, previous)
        }
        previous.cancel()

        // Consumer walked away (cancelled iteration or dropped the stream):
        // stop this browse, and only this one.
        continuation.onTermination = { [weak self] _ in
            self?.tearDown(matching: generation)
        }
        browser.start(queue: queue)
        return stream
    }

    /// Cancels the browse and finishes the current stream. Idempotent.
    public func stop() {
        tearDown(matching: nil)
    }

    private func tearDown(matching generation: UInt64?) {
        let evicted = browse.withLock { state -> Browse in
            if let generation, state.generation != generation {
                return Browse()
            }
            let current = state
            // Keep the counter monotonic so a stale stream cannot match later.
            state = Browse(generation: current.generation)
            return current
        }
        evicted.cancel()
    }
}

/// Turns browse results into addresses.
///
/// A browse result carries the service *instance* name, which is not a
/// hostname: mDNS advertises a service instance name, not necessarily a name
/// that survives being pasted into a URL. Each service is resolved through a
/// connection, and the address the network stack actually picked is reported.
private final class ServiceResolver: Sendable {
    private let queue: DispatchQueue
    private let pending = Mutex<[ObjectIdentifier: NWConnection]>([:])
    /// Global v6 answers already earned during this browse, keyed by the v4
    /// address they were asked about, and including the answers that came back
    /// empty.
    ///
    /// The browse re-fires on every unrelated network change, and each time it
    /// did, every host paid a reverse lookup with `NI_NAMEREQD` plus an AAAA
    /// lookup to re-derive the address it had already derived. The empty answer
    /// is the expensive one: a machine with no reverse record holds the
    /// resolver for the full mDNS timeout, and that is the case that repeated.
    /// Nothing is lost by remembering it, because both the record on disk and
    /// the discovered rows keep the v6 address they already have when a browse
    /// reports none: `HostRecord.apply` and `AppModel.carryForward` both write
    /// `ipv6` only when there is one to write.
    ///
    /// One browse's worth, deliberately. A resolver is built by each
    /// `HostDiscovery.start()`, and the browser is started whenever the host
    /// list comes back on screen, so a machine that gains a global v6 address
    /// is asked about again the next time somebody is looking at the list.
    private let globalIPv6Answers = Mutex<[String: String?]>([:])

    /// Passes numbered as they start, and the newest one whose answer has gone
    /// out. A pass that waits on a slow reverse lookup can finish after a newer
    /// one, and its answer would put back a host the newer pass already saw
    /// leave. The consumer takes each answer as the whole truth, so an older
    /// pass is dropped instead of delivered late.
    private struct Passes {
        var started: UInt64 = 0
        var delivered: UInt64 = 0
    }
    private let passes = Mutex(Passes())

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func resolve(_ results: Set<NWBrowser.Result>,
                 completion: @escaping @Sendable ([DiscoveredHost]) -> Void) {
        let group = DispatchGroup()
        let collected = Mutex<[DiscoveredHost]>([])
        let pass = passes.withLock { state -> UInt64 in
            state.started += 1
            return state.started
        }

        for result in results {
            switch result.endpoint {
            case .hostPort(let host, let port):
                guard port.rawValue == CaracalProtocol.apiPort else { continue }
                let literal = Self.literal(host)
                collected.withLock {
                    $0.append(DiscoveredHost(name: literal, host: literal, port: port.rawValue))
                }
            case .service(let name, _, _, _):
                group.enter()
                resolveBothFamilies(endpoint: result.endpoint, name: name) { host in
                    if let host {
                        collected.withLock { $0.append(host) }
                    }
                    group.leave()
                }
            default:
                break
            }
        }

        group.notify(queue: queue) {
            let isNewest = self.passes.withLock { state -> Bool in
                guard pass > state.delivered else { return false }
                state.delivered = pass
                return true
            }
            guard isNewest else { return }
            completion(collected.withLock { $0 }.sorted { $0.name < $1.name })
        }
    }

    func cancelAll() {
        let connections = pending.withLock { state -> [NWConnection] in
            let all = Array(state.values)
            state.removeAll()
            return all
        }
        connections.forEach { $0.cancel() }
    }

    /// Resolves one service on both families and reports a single host.
    ///
    /// IPv4 stays the address the record is reached on: a dual-stack PC
    /// recorded at a global IPv6 address its firewall drops would produce a
    /// second host entry that times out on every request. The v6 address is
    /// recorded beside it rather than instead of it, and
    /// `HostAddresses.candidates` already orders it after `local`, so nothing
    /// about which address gets tried first changes.
    ///
    /// An IPv6-only host still works: with no v4 answer, the v6 address becomes
    /// `host` and there is nothing else to record.
    private func resolveBothFamilies(endpoint: NWEndpoint, name: String,
                                     completion: @escaping @Sendable (DiscoveredHost?) -> Void) {
        let group = DispatchGroup()
        let found = Mutex<(v4: DiscoveredHost?, v6: DiscoveredHost?)>((nil, nil))

        group.enter()
        resolve(endpoint: endpoint, name: name, version: .v4) { host in
            found.withLock { $0.v4 = host }
            group.leave()
        }
        group.enter()
        resolve(endpoint: endpoint, name: name, version: .v6) { host in
            found.withLock { $0.v6 = host }
            group.leave()
        }

        // Off the discovery queue, deliberately. The browser, every resolver
        // connection and their state handlers share that serial queue, and the
        // resolver lookups below block: a host with no reverse record holds
        // `NI_NAMEREQD` for the full mDNS timeout, which on the shared queue
        // would freeze all of discovery behind one machine. The completion is
        // `@Sendable` and lands in a mutex, so the queue hop is safe.
        group.notify(queue: .global(qos: .utility)) {
            let (v4, v6) = found.withLock { $0 }
            // An unreachable answer is an advertisement, not an address, and
            // everything below this line is about addresses. Split them out
            // first so a blocked v6 cannot be mistaken for a usable one.
            let reachableV4 = v4.flatMap { $0.reachable ? $0 : nil }
            let reachableV6 = v6.flatMap { $0.reachable ? $0 : nil }
            // Only a global unicast v6 address is worth storing. The rest are
            // either unroutable from here or, in the case of the 6to4 and
            // Teredo transition ranges, a slow path to an address the host has
            // in a usable form anyway. Same set moonlight-qt rejects.
            var globalIPv6 = reachableV6.map(\.host).flatMap(HostDiscovery.globalUnicastIPv6)
            if var host = reachableV4 {
                // The connection answers with whichever address the stack
                // picked, which on a LAN is link-local and rightly rejected.
                // Ask the resolver for the machine's own global instead, or
                // reuse what this browse already asked it.
                if globalIPv6 == nil {
                    globalIPv6 = self.rememberedGlobalIPv6(forHostAt: host.host)
                }
                host.ipv6 = globalIPv6
                completion(host)
            } else if let host = reachableV6 {
                // IPv6-only. The literal is the host address, global or not;
                // a link-local one keeps its zone and works exactly as far as
                // that interface, which is as much as it ever could.
                completion(host)
            } else {
                // Neither family got a socket open. The advertisement is still
                // real and the machine is still out there, so it gets reported
                // as unreachable rather than discarded.
                completion(Self.preferredUnreachable(from: [v4, v6]))
            }
        }
    }

    /// The global v6 address for a machine, asked for once per browse.
    ///
    /// A stored empty answer counts: `$0[address]` comes back as
    /// `.some(nil)` for one, which is the difference between "asked, nothing
    /// there" and "not asked yet".
    private func rememberedGlobalIPv6(forHostAt address: String) -> String? {
        if let answered = globalIPv6Answers.withLock({ $0[address] }) {
            return answered
        }
        let found = HostDiscovery.globalIPv6(forHostAt: address)
        globalIPv6Answers.withLock { $0[address] = found }
        return found
    }

    /// Which of the failed attempts to report, when neither family answered.
    ///
    /// Prefers whichever one resolved an address: a name with an address behind
    /// it tells the user which machine is blocked, and a bare service name only
    /// tells them that one is. Nil when both attempts were cancelled, since
    /// teardown is not a verdict about the host.
    private static func preferredUnreachable(from attempts: [DiscoveredHost?]) -> DiscoveredHost? {
        let seen = attempts.compactMap { $0 }
        return seen.first { !$0.host.isEmpty } ?? seen.first
    }

    private func resolve(endpoint: NWEndpoint, name: String,
                         version: NWProtocolIP.Options.Version?,
                         completion: @escaping @Sendable (DiscoveredHost?) -> Void) {
        let parameters = NWParameters.tcp
        if let version,
           let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = version
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        let key = ObjectIdentifier(connection)
        let finished = Mutex(false)

        // Runs once, whichever state arrives first.
        let finish: @Sendable (DiscoveredHost?) -> Void = { [weak self] host in
            let alreadyFinished = finished.withLock { done -> Bool in
                defer { done = true }
                return done
            }
            guard !alreadyFinished else { return }
            self?.pending.withLock { $0[key] = nil }
            connection.cancel()
            completion(host)
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint else {
                    finish(nil)
                    return
                }
                guard port.rawValue == CaracalProtocol.apiPort else {
                    finish(nil)
                    return
                }
                finish(DiscoveredHost(name: name, host: Self.literal(host), port: port.rawValue))
            case .failed, .waiting:
                // Waiting is a verdict here, not a stage worth sitting through.
                // Measured against an AP with client isolation switched on: the
                // connection settles into `.waiting(ENETDOWN)` and stays there,
                // because multicast still floods (so the advertisement arrives)
                // while no unicast packet reaches the host. Holding the
                // connection open would leave the browse result pending
                // indefinitely; reporting nothing at all is what used to make
                // that machine vanish from the list rather than read as blocked.
                finish(Self.unreachable(at: connection.currentPath?.remoteEndpoint, name: name))
            case .cancelled:
                // Teardown, not a verdict about the host.
                finish(nil)
            default:
                break
            }
        }

        pending.withLock { $0[key] = connection }
        connection.start(queue: queue)
    }

    /// An unreachable advertisement, carrying an address and port when the
    /// failed connection had resolved them and a bare name when it had not.
    ///
    /// A connection that never got a path hands its own endpoint back rather
    /// than a resolved one: measured against a blocked host, `remoteEndpoint`
    /// read back as the same `host:port` that went in, and a `.service`
    /// endpoint stays a `.service` endpoint. So this takes an address only when
    /// one is genuinely there and settles for the advertised name otherwise,
    /// which is the common case and still enough to name the machine.
    private static func unreachable(at endpoint: NWEndpoint?, name: String) -> DiscoveredHost {
        guard case .hostPort(let host, let port)? = endpoint, port.rawValue != 0 else {
            return DiscoveredHost(name: name, host: "", port: 0, reachable: false)
        }
        return DiscoveredHost(name: name, host: literal(host), port: port.rawValue,
                              reachable: false)
    }

    private static func literal(_ host: NWEndpoint.Host) -> String {
        DiscoveredAddress.literal(host)
    }
}

/// Turns a resolved endpoint into a string that can be used as a URL host.
enum DiscoveredAddress {
    /// Repairs an address already written to `hosts.json`.
    ///
    /// Builds before this shipped stored IPv4 addresses with their interface
    /// zone attached, which no request could ever use. Rewriting them on load
    /// keeps an existing pairing working; the alternative is a host record
    /// that can never answer and has to be removed and paired again.
    static func normalizedStoredAddress(_ address: String) -> String {
        // A colon means IPv6, where the zone is load-bearing. Only IPv4 zones
        // get dropped.
        guard address.contains("%"), !address.contains(":") else { return address }
        return String(address.prefix { $0 != "%" })
    }

    static func literal(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .name(let name, _):
            name
        case .ipv4(let address):
            // An IPv4Address describes itself with the interface it was seen
            // on: "192.168.1.42%en0". A percent sign is not legal in a URL
            // host, so URLComponents returns nil and every request to that
            // host fails as a bad URL rather than as anything diagnosable. The
            // zone carries no routing meaning for IPv4, so drop it.
            String("\(address)".prefix { $0 != "%" })
        case .ipv6(let address):
            // Kept for IPv6, where a link-local address is unroutable without
            // its zone. URLComponents percent-escapes it on the way into a URL.
            "\(address)"
        @unknown default:
            "\(host)"
        }
    }
}

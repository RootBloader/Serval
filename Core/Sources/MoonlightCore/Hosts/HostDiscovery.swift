import Darwin
import dnssd
import Foundation
import Synchronization

/// A host advertising itself on the network, before any serverinfo exchange.
public struct DiscoveredHost: Sendable, Hashable {
    /// Advertised service name.
    public var name: String
    /// The address to prefer. IPv4 whenever the host has one, which is what
    /// keeps a dual-stack PC from being recorded at an address its firewall
    /// drops. ``HostPresence`` replaces it with the address that answered.
    public var host: String
    /// A global unicast IPv6 address for the same machine, when it has one.
    public var ipv6: String?
    /// Every address the machine advertises right now, best first.
    public var addresses: [String]
    /// Whether ``addresses`` is the whole set. True once the address query has
    /// been quiet long enough that a missing family is really missing. Only
    /// then does "no global IPv6 here" clear one that was stored earlier; a
    /// lookup still in progress proves nothing.
    public var addressesAreComplete: Bool
    /// Fixed Caracal API port.
    public var port: UInt16
    /// The host's serverinfo uuid. Bonjour advertisements do not carry it, so
    /// discovery leaves it nil until a probe has asked the machine.
    public var hostUUID: String?

    /// One address, plus a global IPv6 one when it is known.
    public init(name: String, host: String, ipv6: String? = nil,
                port: UInt16 = CaracalProtocol.apiPort, hostUUID: String? = nil) {
        self.name = name
        self.host = host
        self.ipv6 = ipv6
        self.addresses = [host] + [ipv6].compactMap { $0 }.filter { $0 != host }
        self.addressesAreComplete = false
        // Accepts the advertised value so old fixtures keep decoding. Caracal
        // hosts always use the fixed API port.
        _ = port
        self.port = CaracalProtocol.apiPort
        self.hostUUID = hostUUID
    }

    /// Everything one machine advertises. Nil when that is no address at all.
    public init?(name: String, addresses: [String], complete: Bool, hostUUID: String? = nil) {
        let ordered = DiscoveredAddress.bestFirst(addresses)
        guard let best = ordered.first else { return nil }
        self.name = name
        self.host = best
        self.ipv6 = ordered.first { HostDiscovery.globalUnicastIPv6($0) != nil }
        self.addresses = ordered
        self.addressesAreComplete = complete
        self.port = CaracalProtocol.apiPort
        self.hostUUID = hostUUID
    }
}

/// Everything discovery knows at one moment. Each one replaces the last.
public struct DiscoverySnapshot: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case searching
        /// macOS refused this app the local network, so an empty list says
        /// nothing about which hosts are out there.
        case blocked
        /// The system's Bonjour service went away. `hosts` is what it said
        /// last, and the browse is being restarted.
        case interrupted
    }

    public var hosts: [DiscoveredHost]
    public var state: State

    public init(hosts: [DiscoveredHost], state: State = .searching) {
        self.hosts = hosts
        self.state = state
    }
}

/// Bonjour browser for Caracal. Browsing runs only between `start()` and
/// `stop()`; callers browse while their UI is on screen.
///
/// It opens no connection to anything. An address is what the machine
/// advertises, kept current by the system for as long as the browse runs, and
/// whether the machine answers there is the serverinfo probe's question. The
/// two used to be one step, which made every host wait for the slowest: a PC
/// with no IPv6 address, or one that was asleep, held back the whole list.
public final class HostDiscovery: Sendable {
    private struct Browse {
        /// Bumped on every `start()`. A stream that ends after a newer browse
        /// has replaced it must not cancel the newer one, so teardown requests
        /// carry the generation they mean.
        var generation: UInt64 = 0
        var session: BonjourSession?
        var continuation: AsyncStream<DiscoverySnapshot>.Continuation?

        func cancel() {
            session?.cancel()
            continuation?.finish()
        }
    }

    private let browse = Mutex(Browse())
    private let serviceType: String
    private let interfaceIndex: UInt32

    public init() {
        serviceType = CaracalProtocol.bonjourServiceType
        interfaceIndex = UInt32(kDNSServiceInterfaceIndexAny)
    }

    /// Tests browse a private service type, on this Mac only.
    init(serviceType: String, interfaceIndex: UInt32) {
        self.serviceType = serviceType
        self.interfaceIndex = interfaceIndex
    }

    /// The address if it is a global unicast IPv6 one, otherwise nil.
    ///
    /// Rejects link-local `fe80::/10`, site-local `fec0::/10`, unique local
    /// `fc00::/7`, 6to4 `2002::/16` and Teredo `2001::/32`, plus loopback and
    /// the unspecified address, the same set moonlight-qt rejects. Anything
    /// that is not IPv6 at all is rejected too, so this doubles as the family
    /// test.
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

    /// Starts browsing and returns a stream of the current picture. Calling
    /// `start()` again tears down the previous browse first; its stream
    /// finishes. The stream does not end on its own: a browse the system drops
    /// is reopened.
    public func start() -> AsyncStream<DiscoverySnapshot> {
        // Each snapshot is the whole truth, so a slow reader wants the newest
        // one and has no use for the ones it missed.
        let (stream, continuation) = AsyncStream<DiscoverySnapshot>
            .makeStream(bufferingPolicy: .bufferingNewest(1))
        let session = BonjourSession(serviceType: serviceType, interfaceIndex: interfaceIndex) {
            continuation.yield($0)
        }

        // Install and evict in one critical section: two concurrent start()
        // calls that each stopped-then-stored would leave one browse with
        // nothing referencing it, uncancellable for the life of the process.
        let (generation, previous) = browse.withLock { state -> (UInt64, Browse) in
            let previous = state
            state = Browse(generation: previous.generation + 1,
                           session: session, continuation: continuation)
            return (state.generation, previous)
        }
        previous.cancel()

        // Consumer walked away (cancelled iteration or dropped the stream):
        // stop this browse, and only this one.
        continuation.onTermination = { [weak self] _ in
            self?.tearDown(matching: generation)
        }
        session.start()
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

/// Turns a resolved address into a string that can be used as a URL host.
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

    /// The address as text, without a zone, or nil when it is not an IP address.
    static func text(_ address: UnsafePointer<sockaddr>) -> String? {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var v4 = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self).sin_addr
            guard inet_ntop(AF_INET, &v4, &text, socklen_t(text.count)) != nil else { return nil }
        case AF_INET6:
            var v6 = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in6.self).sin6_addr
            guard inet_ntop(AF_INET6, &v6, &text, socklen_t(text.count)) != nil else { return nil }
        default:
            return nil
        }
        return string(text)
    }

    /// Adds the zone to a link-local IPv6 address, which is unroutable without
    /// one. URLComponents escapes the percent on the way into a URL. No other
    /// address gets a zone: it means nothing there, and on an IPv4 address it
    /// makes the URL invalid. Nil when the interface no longer exists.
    static func zoned(_ address: String, interfaceIndex: UInt32) -> String? {
        guard isLinkLocalIPv6(address) else { return address }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(interfaceIndex, &name) != nil else { return nil }
        return address + "%" + string(name)
    }

    /// Orders addresses by how likely each is to be the good way to reach a
    /// machine on this LAN, and drops repeats. Ties sort by text, so the same
    /// set always comes back in the same order.
    ///
    /// Private IPv4 leads, then other IPv4, then unique local and link-local
    /// IPv6. Global IPv6 is last: the host's firewall may drop it, and it
    /// scopes a wired stream as if it were going over the internet.
    static func bestFirst(_ addresses: [String]) -> [String] {
        func rank(_ address: String) -> Int {
            if address.contains(":") {
                if HostDiscovery.globalUnicastIPv6(address) != nil { return 5 }
                return isLinkLocalIPv6(address) ? 4 : 3
            }
            if address.hasPrefix("169.254.") { return 2 }
            return HostAddresses.scope(of: address) == .local ? 0 : 1
        }
        let unique = Set(addresses).filter { !$0.isEmpty }
        return unique.sorted { left, right in
            let (leftRank, rightRank) = (rank(left), rank(right))
            return leftRank == rightRank ? left < right : leftRank < rightRank
        }
    }

    private static func isLinkLocalIPv6(_ address: String) -> Bool {
        guard let first = address.split(separator: ":").first,
              let leading = UInt16(first, radix: 16) else { return false }
        return leading & 0xFFC0 == 0xFE80
    }

    private static func string(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

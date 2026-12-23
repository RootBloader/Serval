import Foundation

/// Every address one machine is known by.
///
/// A host is one physical PC, not one address. The same machine answers on a
/// LAN IPv4 address, possibly a global IPv6 address, possibly a WAN address
/// from outside, and possibly whatever the user typed in; which of those works
/// depends on where the Mac is sitting at the time. Keeping one address per
/// record meant the same PC could appear twice, and meant an address that
/// stopped answering stranded a record for a machine that was up the whole
/// time. moonlight-qt keeps a set and uses whichever responds; so does this.
public struct HostAddresses: Codable, Sendable, Hashable {
    /// LAN address, from Bonjour or from serverinfo's `LocalIP`.
    public var local: String?

    /// Global IPv6 address, when the host has one.
    public var ipv6: String?

    /// Address reachable from outside the LAN, from serverinfo's `ExternalIP`.
    public var remote: String?

    /// Whatever the user typed into the manual-add field.
    public var manual: String?

    /// The address that answered last. Tried first next time, so the usual
    /// case is one request rather than a race.
    public var lastKnownGood: String?

    /// Addresses that belong to this machine but found no slot above: a
    /// second hand-typed name when `manual` is taken, a second global v6.
    /// Filed by ``absorb(_:)`` when an add or a merge proves an address
    /// belongs to a record that already exists. Dropping them
    /// instead would let the same address be typed in again as a new host.
    public var aliases: [String]

    public init(local: String? = nil, ipv6: String? = nil, remote: String? = nil,
                manual: String? = nil, lastKnownGood: String? = nil,
                aliases: [String] = []) {
        self.local = local
        self.ipv6 = ipv6
        self.remote = remote
        self.manual = manual
        self.lastKnownGood = lastKnownGood
        self.aliases = aliases
    }

    private enum CodingKeys: String, CodingKey {
        case local, ipv6, remote, manual, lastKnownGood, aliases
    }

    /// Reads stores written by older builds, which carry no `aliases` key.
    /// Encoding stays synthesized.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        local = try container.decodeIfPresent(String.self, forKey: .local)
        ipv6 = try container.decodeIfPresent(String.self, forKey: .ipv6)
        remote = try container.decodeIfPresent(String.self, forKey: .remote)
        manual = try container.decodeIfPresent(String.self, forKey: .manual)
        lastKnownGood = try container.decodeIfPresent(String.self, forKey: .lastKnownGood)
        aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
    }

    /// Addresses to try, best first, without repeats.
    ///
    /// Order is what a probe falls back through when several answer at once,
    /// and it puts the cheap and likely ahead of the slow and unlikely: the
    /// address that worked last, then the LAN, then anything typed by hand,
    /// then IPv6, then the WAN address, which is the one most likely to be a
    /// router that swallows the request.
    public var candidates: [String] {
        var seen = Set<String>()
        return ([lastKnownGood, local, manual].compactMap { $0 }
                + aliases
                + [ipv6, remote].compactMap { $0 })
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The same addresses as ``candidates``, ordered by which answer to keep
    /// when more than one arrives.
    ///
    /// `candidates` leads with whatever answered last, which is the right
    /// address to send the next request to and the wrong one to settle a race
    /// by. One machine answers on the address it advertises and on the name
    /// typed in, both within microseconds, so which of them wins is scheduling
    /// noise; the winner is written to `lastKnownGood`, which then leads
    /// `candidates`, so the address the next stream connects by moved from one
    /// refresh to the next for no reason. This order does not move: the LAN
    /// address the host advertises, then what was typed by hand, then the
    /// aliases, then anything left, with IPv6 and the WAN address last.
    public var probeOrder: [String] {
        var seen = Set<String>()
        return ([local, manual].compactMap { $0 }
                + aliases
                + [lastKnownGood, ipv6, remote].compactMap { $0 })
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public var isEmpty: Bool {
        candidates.isEmpty
    }

    /// Fills blanks from `other` without overwriting anything already known.
    /// Used when two records turn out to describe one machine.
    public mutating func fillBlanks(from other: HostAddresses) {
        local = local ?? other.local
        ipv6 = ipv6 ?? other.ipv6
        remote = remote ?? other.remote
        manual = manual ?? other.manual
        lastKnownGood = lastKnownGood ?? other.lastKnownGood
        // Whatever still identifies the other record found no slot above,
        // and it is still an address this machine answers on; losing it in
        // a merge would let the same address be typed in again as a brand
        // new host. The WAN address stays out, for the reason `identifying`
        // gives.
        for address in other.identifying {
            absorb(address)
        }
    }

    /// Files one more address this machine turned out to answer on: into the
    /// empty slot its family belongs in, or into `aliases` when that slot is
    /// taken. Never overwrites anything, and an address already on the list
    /// is a no-op.
    public mutating func absorb(_ address: String) {
        guard !address.isEmpty, !candidates.contains(address) else { return }
        if HostDiscovery.globalUnicastIPv6(address) != nil {
            if ipv6 == nil {
                ipv6 = address
                return
            }
        } else if manual == nil {
            manual = address
            return
        }
        aliases.append(address)
    }

    /// Addresses that say *which machine* this is.
    ///
    /// The WAN address is deliberately excluded. Every host behind one router
    /// reports the same `ExternalIP`, so treating it as identifying would fold
    /// an entire LAN into a single record the moment two hosts had been seen
    /// from outside. `lastKnownGood` only counts when it is not just the WAN
    /// address again.
    public var identifying: [String] {
        var seen = Set<String>()
        var values = [local, manual, ipv6].compactMap { $0 } + aliases
        if let lastKnownGood, lastKnownGood != remote {
            values.append(lastKnownGood)
        }
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Whether these describe the same machine as `other`, judged by address
    /// alone. Used only until a host reports its uuid, which is stronger.
    public func intersects(_ other: HostAddresses) -> Bool {
        !Set(identifying).isDisjoint(with: Set(other.identifying))
    }
}

/// Whether a stream is going across the LAN or out to the internet.
///
/// Worth telling apart because the two want different bitrates. A wired LAN
/// carries 100 Mbps without noticing; a home uplink usually cannot, and asking
/// it to try produces a stream that stutters rather than one that looks good.
public enum NetworkScope: String, Codable, Sendable, Hashable, CaseIterable {
    case local
    case remote
}

extension HostAddresses {
    /// Which side of the router an address is on.
    ///
    /// Same test the C core uses for `STREAM_CFG_AUTO`: the private and
    /// loopback ranges are local, everything else is remote. Deciding by
    /// address rather than by which field the address is filed under means a
    /// hand-typed LAN address is still recognised as a LAN address.
    public static func scope(of address: String) -> NetworkScope {
        // Strip anything that is not the address itself: a port, brackets
        // around a literal IPv6 address, a zone index like %en0.
        var host = address.trimmingCharacters(in: .whitespaces).lowercased()
        if host.hasPrefix("[") , let close = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.lastIndex(of: ":") {
            host = String(host[host.startIndex..<colon])
        }
        if let percent = host.firstIndex(of: "%") {
            host = String(host[host.startIndex..<percent])
        }

        if host.isEmpty { return .remote }
        if host == "localhost" || host.hasSuffix(".local") { return .local }

        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, let a = UInt8(parts[0]), let b = UInt8(parts[1]),
           parts[2].allSatisfy(\.isNumber), parts[3].allSatisfy(\.isNumber) {
            switch a {
            case 10, 127: return .local
            case 172 where (16...31).contains(b): return .local
            case 192 where b == 168: return .local
            case 169 where b == 254: return .local
            // 100.64/10, the carrier-grade NAT range. Tailscale and similar
            // hand these out, and a stream over one of those is not going
            // across the open internet.
            case 100 where (64...127).contains(b): return .local
            default: return .remote
            }
        }

        // IPv6: loopback, link-local fe80::/10, and unique local fc00::/7.
        if host.contains(":") {
            if host == "::1" { return .local }
            if host.hasPrefix("fe8") || host.hasPrefix("fe9")
                || host.hasPrefix("fea") || host.hasPrefix("feb") { return .local }
            if let first = host.first, first == "f",
               let second = host.dropFirst().first, second == "c" || second == "d" { return .local }
            return .remote
        }

        // A bare name with no dots is a LAN name; anything with a domain is not.
        return host.contains(".") ? .remote : .local
    }

    /// Scope of the address this host will actually be reached on.
    public var scope: NetworkScope {
        guard let address = candidates.first else { return .local }
        return Self.scope(of: address)
    }
}

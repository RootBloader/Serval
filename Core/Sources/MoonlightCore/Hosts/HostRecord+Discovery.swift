import Darwin
import Foundation

/// What one pass of discovery produced.
///
/// Two lists, because a PC that is on the network and a PC this Mac has a
/// pairing with are not the same thing. `records` is the stored list, brought
/// up to date with whatever discovery just learned about the machines in it.
/// `discoverable` is every host Bonjour can see that no stored record accounts
/// for: ordinary `HostRecord` values, built the same way, but held in memory
/// only. Nothing writes them to disk, and nothing will until the user pairs
/// with one, so a laptop seen once on a hotel network does not become a
/// permanent entry in somebody's host list.
public struct DiscoveryResult: Sendable, Equatable {
    /// The stored hosts, after discovery filled in what it knew about them.
    public var records: [HostRecord]

    /// Hosts on the network that nothing is stored for. Transient.
    public var discoverable: [HostRecord]

    /// Machines that advertised themselves and then refused every connection.
    ///
    /// Deliberately not `HostRecord`s. A record is something the user can
    /// select, pair, wake and stream from, and all of that needs an address
    /// these do not have: a failed connection reports the advertised name and
    /// little else. Minting an address-less record would put a row in the
    /// sidebar that every one of those actions fails on, and send `refresh` down
    /// its "no address on record, remove it and add it again by address" path,
    /// which is the wrong advice for a machine that is plainly on the network.
    ///
    /// So they travel as what they are: evidence that something is advertising
    /// Sunshine and cannot be reached, for the UI to report as a condition of
    /// the network rather than as a host.
    public var unresolved: [DiscoveredHost]

    public init(records: [HostRecord], discoverable: [HostRecord],
                unresolved: [DiscoveredHost] = []) {
        self.records = records
        self.discoverable = discoverable
        self.unresolved = unresolved
    }
}

extension HostRecord {
    /// Whether a user-supplied address reaches this record.
    ///
    /// A Bonjour service advertisement gives discovery an instance name and a
    /// resolved IP address, not necessarily the `.local` hostname somebody
    /// later types. Literal comparison catches addresses already on the
    /// record; the UUID from a serverinfo reply settles aliases that share no
    /// string with the advertisement.
    public func matches(address: String, serverInfo: ServerInfo? = nil) -> Bool {
        let sameLiteral: (String) -> Bool = {
            $0.caseInsensitiveCompare(address) == .orderedSame
        }
        if sameLiteral(name) || addresses.candidates.contains(where: sameLiteral) {
            return true
        }
        guard let knownUUID = hostUUID, let reportedUUID = serverInfo?.uniqueID else {
            return false
        }
        return knownUUID == reportedUUID
    }

    /// A record for a machine discovery just found. Unpaired, not manually
    /// added, and stored nowhere until something saves it.
    public init(discovered: DiscoveredHost) {
        self.init(name: discovered.name,
                  hostUUID: discovered.hostUUID,
                  addresses: HostAddresses(discovered: discovered),
                  port: CaracalProtocol.apiPort,
                  manuallyAdded: false)
    }

    /// The index of the record in `records` that describes the machine
    /// `discovered` found, or nil when none of them does.
    ///
    /// The host's own uuid decides it when both sides have one, since that is
    /// the only key that survives a machine changing every address it has.
    /// Failing that, a record answering on the same address and port is the
    /// same machine.
    public static func index(matching discovered: DiscoveredHost,
                             in records: [HostRecord]) -> Int? {
        if let uuid = discovered.hostUUID,
           let index = records.firstIndex(where: { $0.hostUUID == uuid }) {
            return index
        }
        return records.firstIndex { record in
            record.port == discovered.port && record.addresses.identifying.contains(discovered.host)
        }
    }

    /// Folds a discovery result into this record. Returns whether anything
    /// changed.
    ///
    /// A manual record's name is the user's, so discovery fills its blanks and
    /// touches nothing else. Any other record tracks the host's name and
    /// addresses while the protocol port remains fixed.
    @discardableResult
    public mutating func apply(_ discovered: DiscoveredHost) -> Bool {
        let original = self
        if hostUUID == nil {
            hostUUID = discovered.hostUUID
        }
        // Which slot an address belongs in is decided by the address: a v6
        // literal goes in `ipv6`, never the LAN slot.
        let found = HostAddresses(discovered: discovered)
        if addresses.local == nil {
            addresses.local = found.local
        }
        if let ipv6 = found.ipv6 {
            addresses.ipv6 = ipv6
        }
        if !manuallyAdded {
            name = discovered.name
            if let local = found.local {
                addresses.local = local
            }
        }
        return self != original
    }

    /// Files away what the host reported about itself, and the address the
    /// answer came back on. Returns whether anything changed.
    @discardableResult
    public mutating func absorb(serverInfo: ServerInfo, respondingAddress: String,
                                mac: String? = nil) -> Bool {
        let original = self
        // The uuid the machine just spoke wins over the one on record. They
        // differ after Sunshine is reinstalled, which regenerates the host's
        // state file: keeping the old one left the record identifying a
        // machine that no longer exists, so the same PC advertising itself
        // could never be claimed back by its own record.
        hostUUID = serverInfo.uniqueID ?? hostUUID
        // Whatever answered is what the next connection should try first,
        // including a global v6. The IPv4-first preference against dual-stack
        // race noise lives in `HostProbe.firstResponding`, which
        // holds a global-v6 answer for a grace window and prefers any other
        // candidate that answers inside it; by the time an answer reaches this
        // line it has already survived that preference. A store-level veto
        // here was tried and reverted: it stranded every connection on a dead
        // v4 while the row showed online, the away-from-home case where the
        // global v6 is the only address that works.
        addresses.lastKnownGood = respondingAddress
        // A MAC is ground truth, so a fresh one overwrites a stale one; a nil
        // (the host answered over IPv6, or its ARP entry had aged out) leaves
        // whatever was already known in place, since that is still what the
        // card will wake to.
        if let mac, !mac.isEmpty {
            self.mac = mac
        }
        // Sunshine answers `LocalIP` with `127.0.0.1` when the request arrived
        // over native IPv6, and says so in a source comment: it expects clients
        // to track LAN IPv6 themselves. Storing that would give the host a LAN
        // address pointing at this Mac, so serverinfo never gets to supply a
        // loopback or unspecified one. mDNS is the only source for IPv6.
        // Updating from a fresh non-loopback `LocalIP` heals DHCP lease changes.
        if let localIP = serverInfo.localIP, !localIP.isEmpty, !HostAddresses.isLoopback(localIP) {
            addresses.local = localIP
        } else if addresses.local == nil,
                  HostAddresses.scope(of: respondingAddress) == .local {
            let bare = String(respondingAddress.prefix { $0 != "%" })
            var parsed = in_addr()
            if bare.withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 {
                addresses.local = bare
            }
        }
        // The host is the only source for this, and it overwrites rather than
        // filling a blank. Caracal keeps `external_ip` current from the
        // gateway's UPnP IGD, so a WAN address that changed under the host is
        // corrected here on the next answer; a stored address that nothing
        // updates is exactly how a client ends up aiming at a network the host
        // left. An empty answer clears it for the same reason: the host says so
        // when its WAN stops being publicly reachable, and keeping the last
        // good address then would send every remote attempt somewhere dead.
        addresses.remote = serverInfo.externalIP.flatMap { $0.isEmpty ? nil : $0 }
        // The host advertises its own name in serverinfo; an address makes a
        // poor label beside it. Adopt the reported name when the record has no
        // real one yet, meaning it is empty or still just one of the host's own
        // addresses (a host added by IP). A name Bonjour or the user gave stands.
        if let hostname = serverInfo.hostname, !hostname.isEmpty,
           name.isEmpty || addresses.candidates.contains(name) {
            name = hostname
        }
        return self != original
    }
}

extension HostAddresses {
    /// Files a discovery result's addresses by family.
    ///
    /// `host` is IPv4 or a hostname in the ordinary case, but an IPv6-only
    /// machine resolves to a v6 literal, and a literal in the LAN slot is
    /// exactly the bug.12 existed to fix. So the colon test decides, not
    /// the field the address arrived in.
    public init(discovered host: DiscoveredHost) {
        // No remote address: Bonjour only carries what is on this LAN, and the
        // host's own `ExternalIP` in serverinfo is the only thing that knows
        // the outside one. `HostRecord.absorb(serverInfo:)` files that.
        if let global = HostDiscovery.globalUnicastIPv6(host.host) {
            self.init(local: nil, ipv6: host.ipv6 ?? global)
        } else {
            self.init(local: host.host, ipv6: host.ipv6)
        }
    }

    /// Whether an address points back at whoever is asking.
    public static func isLoopback(_ address: String) -> Bool {
        let bare = String(address.prefix { $0 != "%" }).lowercased()
        return bare == "::1" || bare == "::" || bare == "0.0.0.0"
            || bare == "localhost" || bare.hasPrefix("127.")
    }
}

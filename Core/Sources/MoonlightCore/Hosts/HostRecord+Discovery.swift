import Darwin
import Foundation

extension HostRecord {
    /// Whether a user-supplied address reaches this record.
    ///
    /// A Bonjour service advertisement gives discovery an instance name and a
    /// resolved IP address, not necessarily the `.local` hostname somebody
    /// later types. Literal comparison catches addresses already on the
    /// record; the UUID from a serverinfo reply settles aliases that share no
    /// string with the advertisement. It also settles an address this machine
    /// used to have, which the router has since given to another one.
    public func matches(address: String, serverInfo: ServerInfo? = nil) -> Bool {
        let sameLiteral: (String) -> Bool = {
            $0.caseInsensitiveCompare(address) == .orderedSame
        }
        if let knownUUID = hostUUID, let reportedUUID = serverInfo?.uniqueID {
            return knownUUID == reportedUUID
        }
        return sameLiteral(name) || addresses.candidates.contains(where: sameLiteral)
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
    /// same machine, unless both sides have a uuid and they differ: a router
    /// hands an address one PC gave up to the next one that asks.
    public static func index(matching discovered: DiscoveredHost,
                             in records: [HostRecord]) -> Int? {
        if let uuid = discovered.hostUUID,
           let index = records.firstIndex(where: { $0.hostUUID == uuid }) {
            return index
        }
        return records.firstIndex { record in
            guard record.hostUUID == nil || discovered.hostUUID == nil else { return false }
            return record.port == discovered.port
                && record.addresses.identifying.contains(discovered.host)
        }
    }

    /// Brings this record up to date with what its machine advertises. Returns
    /// whether anything changed.
    ///
    /// The advertisement is live, so it replaces what is stored: a LAN address
    /// the machine no longer has gives way to one it does. A stored global IPv6
    /// address is cleared only by an advertisement known to be complete. A
    /// machine that isn't advertising here at all keeps everything, because
    /// away from home its global addresses are the ones that work.
    ///
    /// A name comes from here only until the host has reported its own. After
    /// that ``absorb(serverInfo:respondingAddress:mac:)`` keeps it.
    @discardableResult
    public mutating func apply(_ discovered: DiscoveredHost) -> Bool {
        let original = self
        if hostUUID == nil {
            hostUUID = discovered.hostUUID
        }
        func isAdvertised(_ address: String?) -> Bool {
            address.map(discovered.addresses.contains) ?? false
        }
        // The address that answered leads when it is IPv4, then the others in
        // the order discovery ranked them. A stored IPv4 address gives way to
        // an IPv6 one only once the advertisement is complete, & an IPv6 one
        // gives way to any IPv4: the two arrive separately after a new lease.
        let lan = ([discovered.host] + discovered.addresses)
            .filter { HostDiscovery.globalUnicastIPv6($0) == nil }
        if let local = lan.first(where: { !$0.contains(":") }) {
            if !isAdvertised(addresses.local) || addresses.local?.contains(":") == true {
                addresses.local = local
            }
        } else if let local = lan.first, !isAdvertised(addresses.local),
                  discovered.addressesAreComplete || addresses.local == nil {
            addresses.local = local
        }
        // A PC with privacy addresses advertises several. Keeping the one on
        // record while it is still good stops the file changing for nothing.
        if let ipv6 = discovered.ipv6 ?? HostDiscovery.globalUnicastIPv6(discovered.host),
           !isAdvertised(addresses.ipv6) {
            addresses.ipv6 = ipv6
        }
        if discovered.addressesAreComplete {
            let isGone: (String) -> Bool = {
                HostDiscovery.globalUnicastIPv6($0) != nil && !isAdvertised($0)
            }
            if let ipv6 = addresses.ipv6, isGone(ipv6) {
                addresses.ipv6 = nil
            }
            addresses.aliases.removeAll(where: isGone)
            if let last = addresses.lastKnownGood, isGone(last), last != addresses.manual {
                addresses.lastKnownGood = addresses.local ?? addresses.manual ?? addresses.ipv6
            }
        }
        if !manuallyAdded, reportedName == nil {
            name = discovered.name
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
        // The host's own name for itself is the label, and renaming the PC
        // renames the row. One the user gave a host stands: that is a manual
        // record whose name is neither an address nor what the host called
        // itself last time.
        if let hostname = serverInfo.hostname, !hostname.isEmpty {
            if name.isEmpty || !manuallyAdded || name == reportedName
                || addresses.candidates.contains(name) {
                name = hostname
            }
            reportedName = hostname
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

import Darwin
import Foundation

/// Wake-on-LAN: the magic packet, the MAC it needs, and where to send it.
///
/// A sleeping PC does not answer serverinfo, so Serval calls it unreachable and
/// there is nothing more to do from the app. moonlight-qt can wake such a host;
/// this is the same trick. The host's network card, kept powered while the rest
/// of the machine sleeps, watches for a frame that carries its own MAC address
/// sixteen times over and powers the machine on when it sees one. That frame is
/// the "magic packet", and it rides inside a UDP broadcast so it reaches a card
/// that no longer holds an IP lease.
///
/// The MAC comes from the host. Sunshine and GFE report it in serverinfo as
/// `mac`, which rides every probe and is read even away from home; that is the
/// primary source (`ServerInfo.mac`, chosen in `AppModel.captureMAC`). The ARP
/// table is the fallback for a host that reports an all-zero MAC or none: once a
/// host has answered on the LAN, the kernel has cached the MAC that replied to
/// the ARP request for its IPv4 address. Reading that table needs a platform
/// binary on macOS 26 and later, where a sandboxed app's `sysctl` dump comes
/// back empty, so serverinfo is what keeps wake working there. Either way the
/// MAC is stored on the record so it survives the machine going to sleep.
public enum WakeOnLAN: Sendable {
    /// Why a wake attempt could not be made. A wake that leaves the building is
    /// never confirmed, so these cover only the setup, not delivery.
    public enum WakeError: Error, Sendable, Equatable {
        case invalidMAC
        case invalidBroadcastAddress
        /// The connection never reached `.ready` before it was cancelled.
        case sendFailed(String)
    }

    /// One address and UDP port that receives a copy of the magic packet.
    public struct Destination: Sendable, Hashable {
        public let address: String
        public let port: UInt16

        public init(address: String, port: UInt16) {
            self.address = address
            self.port = port
        }
    }

    // MARK: - MAC address

    /// Parses a MAC address into its six bytes, upper or lower case, in three
    /// forms: colon-separated ("AA:BB:CC:DD:EE:FF"), hyphen-separated, or bare
    /// twelve hex digits ("AABBCCDDEEFF"). A separated form allows one or two
    /// digits per octet, since the ARP table prints "0:1e:6:..." with leading
    /// zeros stripped. Anything that is not six octets returns nil.
    public static func parseMAC(_ string: String) -> [UInt8]? {
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        let separator: Character? = trimmed.contains(":") ? ":" : (trimmed.contains("-") ? "-" : nil)

        if let separator {
            let groups = trimmed.split(separator: separator, omittingEmptySubsequences: false)
            guard groups.count == 6 else { return nil }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(6)
            for group in groups {
                guard (1...2).contains(group.count),
                      group.allSatisfy(\.isHexDigit),
                      let byte = UInt8(group, radix: 16) else { return nil }
                bytes.append(byte)
            }
            return bytes
        }

        // No separator: exactly twelve hex digits, two per octet.
        guard trimmed.count == 12, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        let chars = Array(trimmed)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        var index = 0
        while index < 12 {
            guard let byte = UInt8(String(chars[index...(index + 1)]), radix: 16) else { return nil }
            bytes.append(byte)
            index += 2
        }
        return bytes
    }

    /// The canonical stored form, "AA:BB:CC:DD:EE:FF", or nil when the input is
    /// not a MAC. Normalizing on the way in means the ARP table's lower-case,
    /// leading-zero-stripped output ("0:1e:...") and a hand-typed address both
    /// land in one shape, so the round-trip comparison and the round-trip
    /// through the store are stable.
    public static func normalizedMAC(_ string: String) -> String? {
        guard let bytes = parseMAC(string) else { return nil }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// The MAC to store from a host-reported serverinfo `mac`, or nil when the
    /// host sent nothing usable. Normalizes to canonical form and rejects the
    /// all-zero placeholder Sunshine emits when it could not read its own
    /// adapter, so a zero MAC falls through to the ARP-table read rather than
    /// being stored as a wake target that can never work.
    public static func reportedMAC(_ raw: String?) -> String? {
        guard let raw, let normalized = normalizedMAC(raw) else { return nil }
        return normalized == "00:00:00:00:00:00" ? nil : normalized
    }

    // MARK: - Magic packet

    /// The Wake-on-LAN magic packet for a MAC: six 0xFF bytes, then the six
    /// address bytes repeated sixteen times, for 102 bytes total. Returns nil
    /// when the MAC does not parse.
    public static func magicPacket(for mac: String) -> Data? {
        guard let bytes = parseMAC(mac) else { return nil }
        var packet = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 {
            packet.append(contentsOf: bytes)
        }
        return packet
    }

    // MARK: - Broadcast address

    /// The /24 subnet broadcast for an IPv4 address: the first three octets kept,
    /// the last set to 255. Returns nil for anything that is not a dotted-quad
    /// IPv4 literal, including a hostname or an IPv6 address.
    ///
    /// A /24 is an assumption, not a fact read from the interface, but it is the
    /// mask on nearly every home LAN, and a directed broadcast to the wrong /24
    /// simply is not delivered rather than going somewhere harmful. The card
    /// only needs one broadcast on its own segment to wake.
    public static func broadcastAddress(forIPv4 address: String) -> String? {
        let bare = String(address.prefix { $0 != "%" })
        let parts = bare.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        for part in parts {
            guard let value = UInt8(part) else { return nil }
            octets.append(value)
        }
        return "\(octets[0]).\(octets[1]).\(octets[2]).255"
    }

    // MARK: - ARP resolution

    /// The MAC currently cached for an IPv4 address in the kernel's ARP table,
    /// in canonical form, or nil when there is no entry.
    ///
    /// The ARP table is read through the routing socket's `NET_RT_FLAGS` dump,
    /// the same source `arp -a` reads. An entry exists only for an address the
    /// kernel has recently talked to on the local segment, which is exactly the
    /// state right after a host has answered serverinfo, so this is called then.
    /// A host reached over IPv6, or one whose entry has aged out, returns nil and
    /// the record keeps whatever MAC it already had.
    public static func macAddress(forIPv4 address: String) -> String? {
        var target = in_addr()
        let bare = String(address.prefix { $0 != "%" })
        guard bare.withCString({ inet_pton(AF_INET, $0, &target) }) == 1 else { return nil }

        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, Int32(RTF_LLINFO)]
        var length = 0
        guard sysctl(&mib, u_int(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: length)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            sysctl(&mib, u_int(mib.count), raw.baseAddress, &length, nil, 0) == 0
        }
        guard ok else { return nil }

        return buffer.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            let headerSize = MemoryLayout<rt_msghdr>.stride
            var cursor = 0
            while cursor + headerSize <= length {
                let messageStart = base.advanced(by: cursor)
                let msglen = Int(messageStart.load(fromByteOffset: 0, as: UInt16.self))
                guard msglen >= headerSize, cursor + msglen <= length else { break }

                // The addresses follow the fixed header: a sockaddr_inarp (laid
                // out like sockaddr_in for the fields read here) then a
                // sockaddr_dl carrying the link-layer address.
                let sinStart = cursor + headerSize
                let sinLen = Int(raw.load(fromByteOffset: sinStart, as: UInt8.self))
                if sinLen >= 8 {
                    let sinAddr = raw.load(fromByteOffset: sinStart + 4, as: UInt32.self)
                    if sinAddr == target.s_addr {
                        let sdlStart = sinStart + roundup(sinLen)
                        // sockaddr_dl: sdl_len, sdl_family, sdl_index(2),
                        // sdl_type, sdl_nlen, sdl_alen, sdl_slen, then sdl_data.
                        if sdlStart + 8 <= length {
                            let nlen = Int(raw.load(fromByteOffset: sdlStart + 5, as: UInt8.self))
                            let alen = Int(raw.load(fromByteOffset: sdlStart + 6, as: UInt8.self))
                            let macStart = sdlStart + 8 + nlen
                            if alen == 6, macStart + 6 <= length {
                                var octets: [UInt8] = []
                                for offset in 0..<6 {
                                    octets.append(raw.load(fromByteOffset: macStart + offset, as: UInt8.self))
                                }
                                return octets.map { String(format: "%02X", $0) }.joined(separator: ":")
                            }
                        }
                    }
                }
                cursor += msglen
            }
            return nil
        }
    }

    /// Rounds a sockaddr length up to the 4-byte boundary the routing socket
    /// packs its addresses on. A zero length still advances one slot.
    private static func roundup(_ length: Int) -> Int {
        length > 0 ? ((length + 3) & ~3) : 4
    }

    // MARK: - Sending

    /// The destinations Caracal hosts listen for Wake-on-LAN on.
    ///
    /// Ports 9 and 47009 are conventional static targets. Caracal's five
    /// fixed protocol ports are included as additional wake targets. Sending to the
    /// known addresses helps routers that accept directed packets; sending to
    /// the limited and interface broadcasts reaches a sleeping adapter on the
    /// current LAN without guessing that LAN's subnet mask.
    public static func destinations(
        hostAddresses: [String],
        broadcastAddresses: [String]
    ) -> [Destination] {
        let staticPorts: [UInt16] = [9, 47009]
        let ports = staticPorts + [
            CaracalProtocol.apiPort,
            CaracalProtocol.rtspPort,
            CaracalProtocol.controlPort,
            CaracalProtocol.videoPort,
            CaracalProtocol.audioPort,
        ]
        var seen = Set<Destination>()
        var result: [Destination] = []
        for address in hostAddresses + broadcastAddresses where !address.isEmpty {
            for port in ports {
                let destination = Destination(address: address, port: port)
                if seen.insert(destination).inserted { result.append(destination) }
            }
        }
        return result
    }

    /// Sends the packet to every known host address and every real broadcast
    /// address on this Mac's active interfaces. Returns the number of UDP
    /// datagrams accepted by the kernel.
    public static func wake(
        mac: String,
        hostAddresses: [String]
    ) async throws -> Int {
        guard let packet = magicPacket(for: mac) else { throw WakeError.invalidMAC }
        let broadcasts = ["255.255.255.255"] + localBroadcastAddresses()
        let targets = destinations(hostAddresses: hostAddresses,
                                   broadcastAddresses: broadcasts)
        guard !targets.isEmpty else { throw WakeError.invalidBroadcastAddress }
        return try await Task.detached(priority: .userInitiated) {
            try send(packet, to: targets)
        }.value
    }

    /// Compatibility entry point for one explicit broadcast destination.
    public static func wake(
        mac: String,
        broadcastAddress: String,
        port: UInt16 = 9,
        timeout: Duration = .seconds(2)
    ) async throws {
        guard let packet = magicPacket(for: mac) else { throw WakeError.invalidMAC }
        guard !broadcastAddress.isEmpty else { throw WakeError.invalidBroadcastAddress }
        _ = timeout // A UDP send is synchronous and has no response to await.
        _ = try await Task.detached(priority: .userInitiated) {
            try send(packet, to: [Destination(address: broadcastAddress, port: port)])
        }.value
    }

    /// Broadcast addresses supplied by active IPv4 interfaces, using their
    /// actual netmasks instead of assuming every home network is a /24.
    static func localBroadcastAddresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }

        var result: [String] = []
        var seen = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0,
                  flags & IFF_LOOPBACK == 0,
                  flags & IFF_BROADCAST != 0,
                  let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  let broadcast = interface.ifa_dstaddr else { continue }

            var internetAddress = broadcast.withMemoryRebound(
                to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &internetAddress, &buffer,
                            socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let string = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)),
                                as: UTF8.self)
            if seen.insert(string).inserted { result.append(string) }
        }
        return result
    }

    /// IPv4 literals ahead of everything else, each group in its original order.
    ///
    /// `send` resolves every destination with `getaddrinfo`, and a host name
    /// from the record (a typed-in `.local` name, say) belongs to a machine
    /// that is asleep, so its lookup waits out the resolver's timeout, once per
    /// port. The broadcasts are what actually reach a sleeping card, and they
    /// were queued behind those waits.
    static func numericFirst(_ destinations: [Destination]) -> [Destination] {
        func isIPv4Literal(_ address: String) -> Bool {
            var parsed = in_addr()
            let bare = String(address.prefix { $0 != "%" })
            return bare.withCString { inet_pton(AF_INET, $0, &parsed) } == 1
        }
        return destinations.filter { isIPv4Literal($0.address) }
            + destinations.filter { !isIPv4Literal($0.address) }
    }

    /// Sends with a BSD UDP socket because Network.framework does not expose
    /// `SO_BROADCAST`. A destination that cannot be resolved or routed does not
    /// prevent the remaining copies from being attempted.
    private static func send(_ packet: Data, to destinations: [Destination]) throws -> Int {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else {
            throw WakeError.sendFailed(String(cString: strerror(errno)))
        }
        defer { close(descriptor) }

        var enabled: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_BROADCAST, &enabled,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw WakeError.sendFailed(String(cString: strerror(errno)))
        }

        var sent = 0
        var lastError: String?
        var resolvedCache: [String: [sockaddr_in]] = [:]

        for destination in numericFirst(destinations) {
            let bareAddress = String(destination.address.prefix { $0 != "%" })
            let resolved: [sockaddr_in]
            if let cached = resolvedCache[bareAddress] {
                resolved = cached
            } else {
                var hints = addrinfo()
                hints.ai_family = AF_INET
                hints.ai_socktype = SOCK_DGRAM
                hints.ai_protocol = IPPROTO_UDP
                var addresses: UnsafeMutablePointer<addrinfo>?
                let resolution = bareAddress.withCString { host in
                    getaddrinfo(host, nil, &hints, &addresses)
                }
                if resolution == 0, let addresses {
                    defer { freeaddrinfo(addresses) }
                    var list: [sockaddr_in] = []
                    var current: UnsafeMutablePointer<addrinfo>? = addresses
                    while let info = current {
                        if info.pointee.ai_family == AF_INET,
                           let addr = info.pointee.ai_addr,
                           Int(info.pointee.ai_addrlen) >= MemoryLayout<sockaddr_in>.size {
                            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                            list.append(sin)
                        }
                        current = info.pointee.ai_next
                    }
                    resolved = list
                } else {
                    lastError = String(cString: gai_strerror(resolution))
                    resolved = []
                }
                resolvedCache[bareAddress] = resolved
            }

            for var sin in resolved {
                sin.sin_port = destination.port.bigEndian
                let result = withUnsafePointer(to: &sin) { sinPtr in
                    sinPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        packet.withUnsafeBytes { bytes in
                            Darwin.sendto(descriptor, bytes.baseAddress, bytes.count, 0,
                                          saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if result == packet.count {
                    sent += 1
                } else {
                    lastError = String(cString: strerror(errno))
                }
            }
        }
        guard sent > 0 else {
            throw WakeError.sendFailed(lastError ?? "no IPv4 destination accepted the packet")
        }
        return sent
    }

    // MARK: - Offer predicate

    /// Whether Serval should offer to wake this host right now.
    ///
    /// Three things have to hold: the host is paired (waking a host we cannot
    /// then stream to serves nothing), a MAC is on record (there is nothing to
    /// send without one), and it is not currently reachable (a host that answers
    /// is already awake). The offline test is the caller's live state; the other
    /// two live on the record.
    public static func shouldOffer(for host: HostRecord, isReachable: Bool) -> Bool {
        guard !isReachable else { return false }
        guard host.pairState == .paired else { return false }
        guard let mac = host.mac, !mac.isEmpty else { return false }
        return true
    }
}

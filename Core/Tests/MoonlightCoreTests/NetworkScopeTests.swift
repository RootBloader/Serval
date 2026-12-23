import Testing
@testable import MoonlightCore

/// Which side of the router an address is on decides which bitrate a stream
/// gets, so a wrong answer here is a stream that either looks compressed on a
/// LAN or saturates an uplink from a hotel.
@Suite("Network scope")
struct NetworkScopeTests {
    @Test("Private IPv4 ranges are local")
    func privateRangesAreLocal() {
        for address in ["192.168.1.42", "10.0.0.5", "172.16.4.1", "172.31.255.254",
                        "127.0.0.1", "169.254.9.9", "100.101.102.103"] {
            #expect(HostAddresses.scope(of: address) == .local, "\(address)")
        }
    }

    @Test("Public IPv4 addresses are remote")
    func publicRangesAreRemote() {
        for address in ["203.0.113.7", "8.8.8.8", "172.32.0.1", "172.15.0.1",
                        "192.167.1.1", "100.128.0.1"] {
            #expect(HostAddresses.scope(of: address) == .remote, "\(address)")
        }
    }

    @Test("A port does not change the answer")
    func portsAreIgnored() {
        #expect(HostAddresses.scope(of: "192.168.1.42:47989") == .local)
        #expect(HostAddresses.scope(of: "203.0.113.7:47989") == .remote)
    }

    @Test("IPv6 literals, bracketed and with a zone index")
    func ipv6() {
        #expect(HostAddresses.scope(of: "::1") == .local)
        #expect(HostAddresses.scope(of: "fe80::1c2b:3d4e%en0") == .local)
        #expect(HostAddresses.scope(of: "fd12:3456::1") == .local)
        #expect(HostAddresses.scope(of: "[2001:db8::42]:47989") == .remote)
        #expect(HostAddresses.scope(of: "2001:db8::42") == .remote)
    }

    @Test("Names: bare and .local are LAN, a domain is not")
    func names() {
        #expect(HostAddresses.scope(of: "gaming-pc") == .local)
        #expect(HostAddresses.scope(of: "gaming-pc.local") == .local)
        #expect(HostAddresses.scope(of: "localhost") == .local)
        #expect(HostAddresses.scope(of: "gamepc.example.com") == .remote)
    }

    @Test("A record is scoped by the address it will actually use")
    func recordUsesItsFirstCandidate() {
        // A record holding both is local while the LAN address answers, and
        // becomes remote once it is the WAN address that last worked.
        let both = HostAddresses(local: "192.168.1.42", remote: "203.0.113.7")
        #expect(both.scope == .local)

        var away = both
        away.lastKnownGood = "203.0.113.7"
        #expect(away.scope == .remote)
    }

    @Test("An empty record does not claim to be on the internet")
    func emptyRecord() {
        #expect(HostAddresses().scope == .local)
        #expect(HostAddresses.scope(of: "") == .remote)
    }
}

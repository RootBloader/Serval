import MoonlightCore
import Testing

@Suite struct HostAddressParserTests {

    @Test func hostname() {
        let parsed = HostAddressParser.parse("gamepc")
        #expect(parsed?.host == "gamepc")
        #expect(parsed?.port == nil)
    }

    @Test func ipv4() {
        let parsed = HostAddressParser.parse("192.168.1.43")
        #expect(parsed?.host == "192.168.1.43")
        #expect(parsed?.port == nil)
    }

    @Test func ipv4WithPort() {
        let parsed = HostAddressParser.parse("192.168.1.43:48989")
        #expect(parsed?.host == "192.168.1.43")
        #expect(parsed?.port == 48989)
    }

    @Test func bareIPv6KeepsItsColons() {
        let parsed = HostAddressParser.parse("fe80::1")
        #expect(parsed?.host == "fe80::1")
        #expect(parsed?.port == nil)
    }

    @Test func bracketedIPv6WithPort() {
        let parsed = HostAddressParser.parse("[fe80::1]:47989")
        #expect(parsed?.host == "fe80::1")
        #expect(parsed?.port == 47989)
    }

    @Test func emptyInputRejected() {
        #expect(HostAddressParser.parse("") == nil)
    }

    @Test func garbageRejected() {
        #expect(HostAddressParser.parse(":::") == nil)
    }

    // getaddrinfo reads a name whose last label is all digits as an address in
    // inet_aton shorthand ("192.168.1" is 192.168.0.1), and an out-of-range
    // octet is a mistyped address, not a hostname.
    @Test func numericLookalikesOfAnAddressAreRejected() {
        #expect(HostAddressParser.parse("192.168.1") == nil)
        #expect(HostAddressParser.parse("192.168.1.256") == nil)
        #expect(HostAddressParser.parse("999.1.1.1:9411") == nil)
        #expect(HostAddressParser.parse("12345") == nil)
        // A digit in an earlier label, or a name that merely ends in letters,
        // is still a hostname.
        #expect(HostAddressParser.parse("pc1.example.com")?.host == "pc1.example.com")
        #expect(HostAddressParser.parse("10gbe-pc")?.host == "10gbe-pc")
    }

    // A half-typed IPv4 like "192." is neither a valid address nor a valid
    // hostname (the trailing dot leaves an empty label), so it parses to nil
    // and the manual add refuses it before any record is created.
    @Test func partialNumericAddressRejected() {
        #expect(HostAddressParser.parse("192.") == nil)
        #expect(HostAddressParser.parse("192.168.") == nil)
        #expect(HostAddressParser.parse(".gamepc") == nil)
    }
}

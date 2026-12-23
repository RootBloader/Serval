import Foundation
import Testing
@testable import MoonlightCore

@Suite struct GlobalUnicastIPv6Tests {
    @Test(arguments: [
        "fe80::1",                       // link-local
        "fe80::1%en0",                   // link-local with a zone
        "fec0::1",                       // site-local
        "fc00::1",                       // unique local
        "fd12:3456::1",                  // unique local, the half people use
        "2002:c000:204::1",              // 6to4
        "2001:0:4136:e378::1",           // Teredo
        "::1",                           // loopback
        "::",                            // unspecified
        "192.168.1.42",                 // not IPv6 at all
        "gaming-pc.local"                  // a name
    ])
    func theseAreNotGlobalUnicast(_ address: String) {
        #expect(HostDiscovery.globalUnicastIPv6(address) == nil)
    }

    @Test(arguments: [
        "2001:db8:1:1::1",               // an ordinary global address
        "2001:db8::1",                   // documentation range, still 2001::/16
        "2a00:1450:4009:81a::200e",      // a European allocation
        "3fff::1"                        // the top of 2000::/3
    ])
    func theseAre(_ address: String) {
        #expect(HostDiscovery.globalUnicastIPv6(address) == address)
    }

    @Test func teredoIsRejectedWithoutTakingTheRestOf2001WithIt() {
        // 2001::/32 is Teredo; 2001::/16 is ordinary global space, and
        // rejecting the wider prefix would throw away real addresses.
        #expect(HostDiscovery.globalUnicastIPv6("2001:0000:4136:e378::1") == nil)
        #expect(HostDiscovery.globalUnicastIPv6("2001:4860:4860::8888") != nil)
    }
}

@Suite struct HostIPv6RecordingTests {
    private func store() -> (HostStore, URL) {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        return (HostStore(directory: directory), directory)
    }

    @Test func aDiscoveryResultWithBothFamiliesRecordsBoth() async throws {
        // The test that failed before this package existed.
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }

        let discovered = DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42",
                                        ipv6: "2001:db8:1:1::1", port: 47989)
        let found = try await store.merge(discovered: [discovered]).discoverable
        #expect(found.count == 1)
        #expect(found[0].addresses.local == "192.168.1.42")
        #expect(found[0].addresses.ipv6 == "2001:db8:1:1::1")
    }

    @Test func anIPv6OnlyHostDoesNotPutItsAddressInTheLANSlot() async throws {
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }

        let discovered = DiscoveredHost(name: "GAMING-PC", host: "2001:db8:1:1::1",
                                        port: 47989)
        let found = try await store.merge(discovered: [discovered]).discoverable
        #expect(found[0].addresses.ipv6 == "2001:db8:1:1::1")
        #expect(found[0].addresses.local == nil)
    }

    @Test func bothFamiliesForOneServiceStayOneRecordThroughMergeAndApply() async throws {
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Seen once with v4 only and paired, so there is a stored record for
        // the second sighting to land on rather than becoming a second row.
        let first = try await store.merge(discovered: [
            DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42", port: 47989)
        ])
        var paired = try #require(first.discoverable.first)
        paired.pairState = .paired
        try await store.upsert(paired)

        let merged = try await store.merge(discovered: [
            DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42",
                           ipv6: "2001:db8:1:1::1", port: 47989)
        ])
        #expect(merged.discoverable.isEmpty)
        #expect(merged.records.count == 1)
        #expect(merged.records[0].id == paired.id)
        #expect(merged.records[0].addresses.local == "192.168.1.42")
        #expect(merged.records[0].addresses.ipv6 == "2001:db8:1:1::1")
    }

    @Test func anIPv4OnlyHostRecordsExactlyAsItAlwaysDid() async throws {
        // IPv4 first is deliberate: recording a v6 address beside it must not
        // change which address gets tried.
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }

        let found = try await store.merge(discovered: [
            DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42", port: 47989)
        ]).discoverable
        #expect(found[0].addresses.local == "192.168.1.42")
        #expect(found[0].addresses.ipv6 == nil)
        #expect(found[0].addresses.candidates.first == "192.168.1.42")
    }

    @Test func recordingIPv6DoesNotChangeWhichAddressIsTriedFirst() {
        let addresses = HostAddresses(local: "192.168.1.42",
                                      ipv6: "2001:db8:1:1::1")
        #expect(addresses.candidates == ["192.168.1.42", "2001:db8:1:1::1"])
        // And the scope still reads local, so the LAN bitrate still applies.
        #expect(addresses.scope == .local)
    }

    @Test func aRecordWrittenBeforeThisIsBackfilledOnLoad() async throws {
        // Nothing ever wrote `ipv6`, so an IPv6-only host could only have
        // landed in `local`. A paired record is never rebuilt, so it would keep
        // that shape forever.
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let json = """
            [{"id":"\(UUID().uuidString)","name":"GAMING-PC","port":47989,
              "manuallyAdded":false,"pairState":"paired",
              "addresses":{"local":"2001:db8:1:1::1"}}]
            """
        try Data(json.utf8).write(to: directory.appending(path: "hosts.json"))

        let store = HostStore(directory: directory)
        try await store.load()
        let records = await store.all()
        #expect(records[0].addresses.ipv6 == "2001:db8:1:1::1")
        #expect(records[0].addresses.local == nil)
        // The pairing survives, which is the whole reason for repairing rather
        // than rebuilding.
        #expect(records[0].pairState == .paired)
    }

    @Test(arguments: ["127.0.0.1", "::1", "0.0.0.0", "::", "localhost", "127.0.1.1"])
    func serverinfoCannotHandThisMacsOwnAddressToTheHost(_ address: String) {
        // Sunshine reports LocalIP as 127.0.0.1 whenever the request arrived
        // over native IPv6, so this becomes reachable the moment a v6 address
        // is recorded at all.
        #expect(HostAddresses.isLoopback(address))
    }

    @Test func realAddressesAreNotLoopback() {
        for address in ["192.168.1.42", "2001:db8:1:1::1", "gaming-pc.local", "10.0.0.1"] {
            #expect(!HostAddresses.isLoopback(address))
        }
    }

    @Test func backfillLeavesAnIPv4RecordAlone() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let json = """
            [{"id":"\(UUID().uuidString)","name":"GAMING-PC","port":47989,
              "manuallyAdded":true,"pairState":"paired",
              "addresses":{"local":"192.168.1.42","manual":"gaming-pc.local",
                           "lastKnownGood":"192.168.1.42"}}]
            """
        try Data(json.utf8).write(to: directory.appending(path: "hosts.json"))

        let store = HostStore(directory: directory)
        try await store.load()
        let records = await store.all()
        #expect(records[0].addresses.local == "192.168.1.42")
        #expect(records[0].addresses.manual == "gaming-pc.local")
        #expect(records[0].addresses.lastKnownGood == "192.168.1.42")
        #expect(records[0].addresses.ipv6 == nil)
    }
}

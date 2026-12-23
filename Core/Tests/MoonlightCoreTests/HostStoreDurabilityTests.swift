import Foundation
import Network
import Testing
@testable import MoonlightCore

/// Persistence and input-validation behaviour that the round-trip tests in
/// `HostStoreTests` and `HostAddressParserTests` do not reach: what survives a
/// relaunch, and what the manual-add field refuses.
@Suite final class HostStoreDurabilityTests {

    // MARK: - Persistence

    /// Discovery can reach the store before whoever calls `load()` does; actor
    /// calls made from independent tasks are not delivered in call order. A
    /// store that saved its empty in-memory array would take the user's paired
    /// hosts and their pinned certificates with it.
    @Test func mutatingBeforeLoadKeepsTheHostsAlreadyOnDisk() async throws {
        let directory = try directory()
        let paired = HostRecord(name: "BASEMENT-PC", hostUUID: "uuid-1",
                                addresses: HostAddresses(local: "192.168.1.44"), port: 47989,
                                pairState: .paired, pinnedServerCertDER: Data([0xCA, 0xFE]),
                                manuallyAdded: true)
        let seeded = HostStore(directory: directory)
        try await seeded.load()
        try await seeded.upsert(paired)

        // A store that has never read the file, folding in a sighting of the
        // machine that is already in it. Filling the blank v6 slot is a write,
        // which is what puts the file at risk.
        let racing = HostStore(directory: directory)
        _ = try await racing.merge(discovered: [
            DiscoveredHost(name: "BASEMENT-PC", host: "192.168.1.44",
                           ipv6: "2001:db8:1:1::1", port: 47989, hostUUID: "uuid-1")
        ])

        let reader = HostStore(directory: directory)
        try await reader.load()
        let records = await reader.all()
        #expect(records.count == 1)

        let survivor = try #require(records.first)
        #expect(survivor.name == "BASEMENT-PC")
        #expect(survivor.pairState == .paired)
        #expect(survivor.pinnedServerCertDER == Data([0xCA, 0xFE]))
        #expect(survivor.addresses.ipv6 == "2001:db8:1:1::1")
    }

    /// Filling a blank is a change, so it has to reach the file. Otherwise the
    /// enrichment lives only until quit, and the next launch rediscovers the
    /// same machine as a second host.
    @Test func fillingBlanksOnAManualRecordSurvivesRelaunch() async throws {
        let directory = try directory()
        // A manual record holds the address the user typed, which is what
        // discovery has to recognize it by.
        let manual = HostRecord(name: "My PC", hostUUID: nil,
                                addresses: HostAddresses(manual: "192.168.1.44"), port: 47989,
                                manuallyAdded: true)
        let seeded = HostStore(directory: directory)
        try await seeded.load()
        try await seeded.upsert(manual)

        let merging = HostStore(directory: directory)
        try await merging.load()
        _ = try await merging.merge(discovered: [
            DiscoveredHost(name: "BASEMENT-PC", host: "192.168.1.44", port: 47989, hostUUID: "uuid-9")
        ])

        let reader = HostStore(directory: directory)
        try await reader.load()
        let records = await reader.all()
        #expect(records.count == 1)

        let record = try #require(records.first)
        #expect(record.hostUUID == "uuid-9")
        #expect(record.addresses.local == "192.168.1.44")
        // What the user typed wins over what the host advertises.
        #expect(record.name == "My PC")
    }

    /// A record that came from discovery is discovery's to maintain: a renamed
    /// host or a new DHCP lease has to land in the record and reach the file.
    @Test func aDiscoveredRecordTracksRenamesAndAddressChanges() async throws {
        let directory = try directory()
        let store = HostStore(directory: directory)
        try await store.load()
        let first = try await store.merge(discovered: [
            DiscoveredHost(name: "old-name", host: "192.168.1.44", port: 47989, hostUUID: "uuid-3")
        ])
        // Pairing is what puts it on disk; only then is there a record for the
        // next sighting to update.
        var paired = try #require(first.discoverable.first)
        paired.pairState = .paired
        try await store.upsert(paired)

        _ = try await store.merge(discovered: [
            DiscoveredHost(name: "new-name", host: "192.168.1.46", port: 48010, hostUUID: "uuid-3")
        ])

        let reader = HostStore(directory: directory)
        try await reader.load()
        let records = await reader.all()
        #expect(records.count == 1)

        let record = try #require(records.first)
        #expect(record.id == paired.id)
        #expect(record.name == "new-name")
        #expect(record.addresses.local == "192.168.1.46")
        #expect(record.port == 9411)
    }

    /// A hosts.json that does not decode used to leave the store believing it
    /// had loaded, so the next pairing saved a one-host list over the file and
    /// every other pinned certificate with it.
    @Test func aFileThatIsNotAHostListIsKeptAsideAndThePairingStillSaves() async throws {
        let directory = try directory()
        let junk = Data("not a host list".utf8)
        try junk.write(to: directory.appending(path: "hosts.json"))

        let store = HostStore(directory: directory)
        await #expect(throws: DecodingError.self) { try await store.load() }

        // The bytes survive under another name, where a person can find them.
        #expect(try Data(contentsOf: directory.appending(path: "hosts.json.unreadable")) == junk)

        // And the app is not stuck: the next pairing saves from an empty list.
        let paired = HostRecord(name: "PC", addresses: HostAddresses(local: "192.168.1.5"),
                                pairState: .paired, pinnedServerCertDER: Data([0x01, 0x02]),
                                manuallyAdded: true)
        try await store.upsert(paired)
        let reader = HostStore(directory: directory)
        try await reader.load()
        #expect(await reader.all().map(\.id) == [paired.id])
    }

    /// A read that fails is not a reason to believe the list is empty.
    @Test(.enabled(if: getuid() != 0))
    func aFileThatCannotBeReadIsNeverSavedOver() async throws {
        let directory = try directory()
        let seeded = HostStore(directory: directory)
        try await seeded.load()
        try await seeded.upsert(HostRecord(name: "BASEMENT-PC",
                                           addresses: HostAddresses(local: "192.168.1.44"),
                                           pairState: .paired,
                                           pinnedServerCertDER: Data([0xCA, 0xFE]),
                                           manuallyAdded: true))

        let file = directory.appending(path: "hosts.json")
        let original = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let store = HostStore(directory: directory)
        var loadThrew = false
        do { try await store.load() } catch { loadThrew = true }
        #expect(loadThrew)

        // A mutation that arrives before any successful read must fail, not
        // save its one record in place of the list.
        var upsertThrew = false
        do { try await store.upsert(HostRecord(name: "other")) } catch { upsertThrew = true }
        #expect(upsertThrew)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == original)
    }

    // MARK: - Ports

    @Test func theProductionAddressBakesInTheTLSAPIPort() {
        let address = HostAddress(host: "gamepc")
        #expect(address.httpPort == 9411)
        #expect(address.httpsPort == 9411)
    }

    // MARK: - Hostnames

    @Test(arguments: ["my_host!", "-bad.local", "bad-.local", "two words", "star*name", "trailing."])
    func malformedHostnamesAreRejected(_ input: String) {
        #expect(HostAddressParser.parse(input) == nil)
    }

    @Test func overlongHostnamesAreRejected() {
        #expect(HostAddressParser.parse(String(repeating: "a", count: 254)) == nil)
        #expect(HostAddressParser.parse(String(repeating: "a", count: 64) + ".local") == nil)
        #expect(HostAddressParser.parse(String(repeating: "a", count: 63) + ".local") != nil)
    }

    // MARK: - Resolved addresses

    /// Regression: a resolved IPv4 address describes itself as
    /// "192.168.1.42%en0", and a percent sign in a URL host makes
    /// URLComponents return nil, so every request to a discovered host failed
    /// as a bad URL. Found against a real Sunshine host during.
    @Test func resolvedIPv4AddressesDropTheInterfaceZone() throws {
        let scoped = try #require(IPv4Address("192.168.1.42%en0"))
        let literal = DiscoveredAddress.literal(.ipv4(scoped))

        #expect(literal == "192.168.1.42")
        #expect(!literal.contains("%"))
        #expect(NvHTTPClient.urlHost(literal) == "192.168.1.42")

        var components = URLComponents()
        components.scheme = "http"
        components.host = NvHTTPClient.urlHost(literal)
        components.port = 47989
        components.path = "/serverinfo"
        #expect(components.url != nil)
    }

    @Test func plainIPv4AddressesSurviveUnchanged() throws {
        let address = try #require(IPv4Address("10.0.0.8"))
        #expect(DiscoveredAddress.literal(.ipv4(address)) == "10.0.0.8")
    }

    /// The zone stays on IPv6, where a link-local address cannot be routed
    /// without it, and the URL host setter escapes the percent itself.
    @Test func linkLocalIPv6KeepsItsZoneAndStillBuildsAURL() throws {
        let address = try #require(IPv6Address("fe80::1%en0"))
        let literal = DiscoveredAddress.literal(.ipv6(address))
        #expect(literal.contains("%en0"))

        var components = URLComponents()
        components.scheme = "http"
        components.host = NvHTTPClient.urlHost(literal)
        components.port = 47989
        components.path = "/serverinfo"
        let url = try #require(components.url)
        #expect(url.absoluteString.contains("%25en0"))
    }

    /// A record written by an earlier build has to keep working, pairing and
    /// pinned certificate included, without the user pairing again.
    @Test func loadRepairsAZonedIPv4AddressAndKeepsThePairing() async throws {
        let directory = try directory()
        let broken = HostRecord(name: "GAMING-PC", hostUUID: nil,
                                addresses: HostAddresses(local: "192.168.1.42%en0"), port: 47989,
                                pairState: .paired, pinnedServerCertDER: Data([0xAB, 0xCD]),
                                manuallyAdded: false)
        let seeded = HostStore(directory: directory)
        try await seeded.load()
        try await seeded.upsert(broken)

        let reader = HostStore(directory: directory)
        try await reader.load()
        let record = try #require(await reader.all().first)
        #expect(record.addresses.local == "192.168.1.42")
        #expect(record.pairState == .paired)
        #expect(record.pinnedServerCertDER == Data([0xAB, 0xCD]))

        // And the repair is written back, not recomputed on every launch.
        let again = HostStore(directory: directory)
        try await again.load()
        #expect(await again.all().first?.addresses.local == "192.168.1.42")
    }

    @Test func loadLeavesLinkLocalIPv6ZonesAlone() async throws {
        let directory = try directory()
        let record = HostRecord(name: "v6", addresses: HostAddresses(local: "fe80::1%en0"), port: 47989,
                                manuallyAdded: true)
        let seeded = HostStore(directory: directory)
        try await seeded.load()
        try await seeded.upsert(record)

        let reader = HostStore(directory: directory)
        try await reader.load()
        #expect(await reader.all().first?.addresses.local == "fe80::1%en0")
    }

    // MARK: - PIN space

    /// The PIN is the entire authentication secret of the handshake, and the
    /// host rate-limits attempts, not this client. 5000 draws from 10000
    /// values yield about 3900 distinct; a space of a few hundred could not
    /// clear 2000.
    @Test func generatedPINsCoverTheFullFourDigitSpace() {
        var seen = Set<String>()
        for _ in 0..<5_000 {
            seen.insert(PairingCrypto.generatePIN())
        }
        #expect(seen.count > 2_000)
        #expect(seen.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isNumber) })
    }

    // MARK: - Helpers

    /// Swift Testing builds one instance per test, so deinit runs after each
    /// test and removes the directories that test created.
    private var scratch: [URL] = []

    deinit {
        for url in scratch {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func directory() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "serval-hosts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratch.append(url)
        return url
    }
}

import Foundation
import MoonlightCore
import Testing

@Suite struct HostStoreTests {

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "HostStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func roundTripThroughSecondInstance() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let paired = HostRecord(
            name: "Gaming Rig",
            hostUUID: "5A8B2C1D-0000-4000-8000-1234567890AB",
            addresses: HostAddresses(local: "192.168.1.43", remote: "203.0.113.7"),
            port: 48989,
            pairState: .paired,
            pinnedServerCertDER: Data([0x30, 0x82, 0x01, 0x0A]),
            manuallyAdded: true
        )
        // Manually added, because that is what an unpaired record has to be to
        // be worth keeping: a load throws out the ones discovery used to save.
        let fresh = HostRecord(name: "gamepc", manuallyAdded: true)

        let store = HostStore(directory: directory)
        try await store.load()
        try await store.upsert(paired)
        try await store.upsert(fresh)

        let reopened = HostStore(directory: directory)
        try await reopened.load()
        let records = await reopened.all()
        #expect(records == [paired, fresh])
    }

    @Test func mergeDedupsAgainstManualEntryByAddress() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let manual = HostRecord(
            name: "Gaming Rig",
            addresses: HostAddresses(local: "192.168.1.43"),
            port: 47989,
            manuallyAdded: true
        )
        let store = HostStore(directory: directory)
        try await store.upsert(manual)

        let merged = try await store.merge(discovered: [
            DiscoveredHost(name: "gamepc", host: "192.168.1.43", port: 47989)
        ])
        #expect(merged.count == 1)
        #expect(merged[0].name == "Gaming Rig")
        #expect(merged[0].manuallyAdded)
    }

    @Test func mergeDedupsAgainstKnownHostUUIDAndFillsBlanks() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let uuid = "5A8B2C1D-0000-4000-8000-1234567890AB"
        let manual = HostRecord(
            name: "Gaming Rig",
            hostUUID: uuid,
            addresses: HostAddresses(local: nil),
            port: 48989,
            manuallyAdded: true
        )
        let store = HostStore(directory: directory)
        try await store.upsert(manual)

        // Same host seen at a different address. The uuid match wins and the
        // blank address fills in while the manual name survives.
        let merged = try await store.merge(discovered: [
            DiscoveredHost(name: "gamepc", host: "10.0.0.5", port: 47989, hostUUID: uuid)
        ])
        #expect(merged.count == 1)
        #expect(merged[0].name == "Gaming Rig")
        #expect(merged[0].port == 9411)
        #expect(merged[0].addresses.local == "10.0.0.5")
        #expect(merged[0].id == manual.id)
    }

    /// A machine on the network that nothing is stored for is something to
    /// pair with, not something to keep.
    @Test func aHostNothingIsStoredForStaysOutOfTheFile() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let manual = HostRecord(
            name: "Gaming Rig",
            addresses: HostAddresses(local: "192.168.1.43"),
            manuallyAdded: true
        )
        let store = HostStore(directory: directory)
        try await store.upsert(manual)

        let merged = try await store.merge(discovered: [
            DiscoveredHost(name: "gamepc", host: "192.168.1.45", port: 47989)
        ])
        #expect(merged == [manual])

        let reopened = HostStore(directory: directory)
        try await reopened.load()
        #expect(await reopened.all() == [manual])
    }

    /// Pairing is what writes a host down. The record handed back by discovery
    /// is an ordinary one, so saving it is an upsert and nothing else.
    @Test func pairingIsWhatSavesADiscoveredHost() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = HostStore(directory: directory)
        var found = HostRecord(discovered: DiscoveredHost(name: "gamepc", host: "192.168.1.45"))
        #expect(found.pairState == .unpaired)
        #expect(!found.manuallyAdded)
        found.pairState = .paired
        found.pinnedServerCertDER = Data([0xCA, 0xFE])
        try await store.upsert(found)

        let reopened = HostStore(directory: directory)
        try await reopened.load()
        let records = await reopened.all()
        #expect(records == [found])

        // And the next pass recognizes it.
        let again = try await reopened.merge(discovered: [
            DiscoveredHost(name: "gamepc", host: "192.168.1.45", port: 47989)
        ])
        #expect(again == [found])
    }

    /// The rows an older build left behind: saved for every machine discovery
    /// ever saw, with no pairing and no way to get one back after a removal.
    ///
    /// Presence decides, not pairing, and a load cannot know what is present, so
    /// a load keeps everything. A merge that can see the machine keeps its row;
    /// a merge that hears other hosts and not this one drops it.
    @Test func mergeDropsUnpairedDiscoveriesOnlyWhenTheyAreGone() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let paired = HostRecord(name: "GAMING-PC", addresses: HostAddresses(local: "192.168.1.42"),
                                pairState: .paired, pinnedServerCertDER: Data([0xCA, 0xFE]))
        let typedIn = HostRecord(name: "gamepc", addresses: HostAddresses(manual: "192.168.1.43"),
                                 manuallyAdded: true)
        // Mid-jumpstart: unpaired, but it holds the certificate the host's own
        // reply pinned, and losing that would mean starting the drive over.
        let jumpstarted = HostRecord(name: "basement",
                                     addresses: HostAddresses(manual: "192.168.1.31"),
                                     pinnedServerCertDER: Data([0xBE, 0xEF]),
                                     manuallyAdded: true)
        let strayHotelPC = HostRecord(name: "SOMEONE-ELSES-PC",
                                      addresses: HostAddresses(local: "10.20.30.40"))

        let seeded = HostStore(directory: directory)
        try await seeded.load()
        for record in [paired, typedIn, jumpstarted, strayHotelPC] {
            try await seeded.upsert(record)
        }

        // A load keeps everything: nothing has browsed yet, so nothing here is
        // evidence that the stray PC is gone.
        let reopened = HostStore(directory: directory)
        try await reopened.load()
        #expect(await reopened.all().count == 4)

        // A pass that can see the stray keeps it, even though it is unpaired and
        // was never added by hand.
        _ = try await reopened.merge(discovered: [
            DiscoveredHost(name: "SOMEONE-ELSES-PC", host: "10.20.30.40", port: 9411)
        ])
        #expect(await reopened.all().count == 4)

        // A pass that hears a different host, and not the stray, drops it.
        _ = try await reopened.merge(discovered: [
            DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42", port: 9411)
        ])
        #expect(await reopened.all() == [paired, typedIn, jumpstarted])

        // And that reached the file rather than being redone every launch.
        let again = HostStore(directory: directory)
        try await again.load()
        #expect(await again.all().count == 3)
    }

    /// Silence is not absence. Bonjour reports an empty set while the browser is
    /// starting and whenever the interface moves, and clearing the list on that
    /// would delete rows on every network change.
    @Test func mergeKeepsUnpairedDiscoveriesWhenNothingWasHeard() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stray = HostRecord(name: "SOMEONE-ELSES-PC",
                               addresses: HostAddresses(local: "10.20.30.40"))
        let store = HostStore(directory: directory)
        try await store.load()
        try await store.upsert(stray)

        _ = try await store.merge(discovered: [])
        #expect(await store.all().count == 1)
    }

    /// A host added by name, meeting itself advertised as an address. The two
    /// share no text, so the uuid a probe learned is what joins them.
    @Test func anIdentifiedAdvertisementUpdatesTheHostAddedByName() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let uuid = "5A8B2C1D-0000-4000-8000-1234567890AB"
        let typedIn = HostRecord(name: "game-pc", hostUUID: uuid,
                                 addresses: HostAddresses(manual: "game-pc"),
                                 pairState: .paired, pinnedServerCertDER: Data([0xCA, 0xFE]),
                                 manuallyAdded: true)
        let store = HostStore(directory: directory)
        try await store.upsert(typedIn)

        // Nobody has asked this one who it is, so it says nothing about the host.
        let unasked = try await store.merge(discovered: [
            DiscoveredHost(name: "GAME-PC", host: "192.168.1.43")
        ])
        #expect(unasked == [typedIn])

        try await store.merge(discovered: [
            DiscoveredHost(name: "GAME-PC", host: "192.168.1.43", ipv6: "2001:db8:1:1::1",
                           hostUUID: uuid)
        ])
        let reopened = HostStore(directory: directory)
        try await reopened.load()
        let records = await reopened.all()
        #expect(records.count == 1)
        let host = try #require(records.first)
        #expect(host.id == typedIn.id)
        #expect(host.pairState == .paired)
        #expect(host.pinnedServerCertDER == Data([0xCA, 0xFE]))
        #expect(host.name == "game-pc")
        #expect(host.addresses.manual == "game-pc")
        #expect(host.addresses.local == "192.168.1.43")
        #expect(host.addresses.ipv6 == "2001:db8:1:1::1")
    }

    /// A PC that was given another address keeps one LAN address on record, the
    /// one it has. The old one used to stay as an alias, and be asked forever.
    @Test func aNewLeaseReplacesTheOldAddress() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = HostStore(directory: directory)
        try await store.upsert(HostRecord(name: "game-pc", hostUUID: "uuid-1",
                                          addresses: HostAddresses(local: "192.168.1.10"),
                                          pairState: .paired))
        let records = try await store.merge(discovered: [
            DiscoveredHost(name: "GAME-PC", host: "192.168.1.43", hostUUID: "uuid-1")
        ])
        #expect(records[0].addresses.candidates == ["192.168.1.43"])
    }

    /// The router gave an offline PC's address to another one. The newcomer's
    /// advertisement must not rewrite the record of the PC that left.
    @Test func anotherPCAtAStoredAddressLeavesTheRecordAlone() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stored = HostRecord(name: "GAME-PC", hostUUID: "uuid-1",
                                addresses: HostAddresses(local: "192.168.1.43"),
                                pairState: .paired)
        let store = HostStore(directory: directory)
        try await store.upsert(stored)
        let records = try await store.merge(discovered: [
            DiscoveredHost(name: "OTHER-PC", host: "192.168.1.43", hostUUID: "uuid-2")
        ])
        #expect(records == [stored])
    }

    /// Typing in the address of a new PC must not land on the host that used to
    /// have it.
    @Test func anAddressBelongsToWhoeverAnswersThere() {
        let host = HostRecord(name: "GAME-PC", hostUUID: "uuid-1",
                              addresses: HostAddresses(local: "192.168.1.43"))
        func info(_ uuid: String?) -> ServerInfo {
            ServerInfo(state: nil, appVersion: "7.1.431.0", gfeVersion: nil, pairStatus: 0,
                       serverCodecModeSupport: 0, uniqueID: uuid)
        }
        #expect(host.matches(address: "192.168.1.43"))
        #expect(host.matches(address: "192.168.1.43", serverInfo: info(nil)))
        #expect(host.matches(address: "game-pc.example.com", serverInfo: info("uuid-1")))
        #expect(!host.matches(address: "192.168.1.43", serverInfo: info("uuid-2")))
    }

    @Test func removeDeletesRecord() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let record = HostRecord(name: "gamepc")
        let store = HostStore(directory: directory)
        try await store.upsert(record)
        try await store.remove(id: record.id)
        #expect(await store.all().isEmpty)
    }
}

@Suite struct HostRecord444Tests {
    @Test func theFourFourFourOptInDefaultsOffAndRoundTrips() throws {
        #expect(!HostRecord(name: "gamepc").prefersYUV444)

        var record = HostRecord(name: "gamepc")
        record.prefersYUV444 = true
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(HostRecord.self, from: data)
        #expect(decoded.prefersYUV444)
        #expect(decoded == record)
    }

    @Test func aRecordWrittenBeforeWP43DecodesWithTheOptInOff() throws {
        // A record from an older build carries no `prefersYUV444` key. It must
        // decode rather than throw, and default the opt-in off.
        let legacy = """
        {"id":"5A8B2C1D-0000-4000-8000-1234567890AB","name":"gamepc",\
        "addresses":{},"port":47989,"pairState":"paired","manuallyAdded":false}
        """
        let record = try JSONDecoder().decode(HostRecord.self, from: Data(legacy.utf8))
        #expect(!record.prefersYUV444)
        #expect(record.pairState == .paired)
    }

    @Test func theOptInSurvivesADiscoveryMerge() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "HostRecord444-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var manual = HostRecord(name: "gamepc",
                                addresses: HostAddresses(manual: "192.168.1.43"),
                                manuallyAdded: true)
        manual.prefersYUV444 = true

        let store = HostStore(directory: directory)
        try await store.upsert(manual)
        // Discovery fills blanks on the same machine; the opt-in must not be one
        // of the fields it clears.
        let discovered = DiscoveredHost(name: "gamepc", host: "192.168.1.43", port: 47989,
                                        hostUUID: "5A8B2C1D-0000-4000-8000-1234567890AB")
        let merged = try await store.merge(discovered: [discovered])
        #expect(merged.count == 1)
        #expect(merged[0].prefersYUV444)
    }
}

@Suite struct HostRecordIconTests {
    @Test func theHostIconDefaultsToPairStateAndRoundTrips() throws {
        #expect(HostRecord(name: "gamepc").iconSymbolName == nil)

        var record = HostRecord(name: "gamepc")
        record.iconSymbolName = "sparkles.tv"
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(HostRecord.self, from: data)
        #expect(decoded.iconSymbolName == "sparkles.tv")
        #expect(decoded == record)
    }

    @Test func anOlderRecordDecodesWithThePairStateIcon() throws {
        let legacy = """
        {"id":"5A8B2C1D-0000-4000-8000-1234567890AB","name":"gamepc",\
        "addresses":{},"pairState":"paired","manuallyAdded":false}
        """
        let record = try JSONDecoder().decode(HostRecord.self, from: Data(legacy.utf8))
        #expect(record.iconSymbolName == nil)
        #expect(record.pairState == .paired)
    }

    @Test func aCustomIconSurvivesMergingDuplicateRecords() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "HostRecordIcon-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let uuid = "5A8B2C1D-0000-4000-8000-1234567890AB"
        let customized = HostRecord(name: "gamepc",
                                    hostUUID: uuid,
                                    addresses: HostAddresses(manual: "gamepc.local"),
                                    manuallyAdded: true,
                                    iconSymbolName: "sparkles.tv")
        let paired = HostRecord(name: "GAME-PC",
                                hostUUID: uuid,
                                addresses: HostAddresses(local: "192.168.1.43"),
                                pairState: .paired,
                                pinnedServerCertDER: Data([1, 2, 3]))

        let store = HostStore(directory: directory)
        try await store.upsert(customized)
        try await store.upsert(paired)
        let info = ServerInfo(state: "SUNSHINE_SERVER_FREE",
                              appVersion: "7.1.431.0",
                              gfeVersion: nil,
                              pairStatus: 1,
                              serverCodecModeSupport: 0,
                              uniqueID: uuid)
        try await store.record(serverInfo: info,
                               respondingAddress: "gamepc.local",
                               for: customized.id)
        let records = await store.all()
        #expect(records.count == 1)
        #expect(records[0].iconSymbolName == "sparkles.tv")
    }

    /// The host's answer replaces a stored remote address instead of filling a
    /// blank, and an answer without one clears it.
    ///
    /// Caracal keeps `external_ip` current from the gateway's UPnP IGD, so the
    /// address moves when the WAN does. Filling only a blank left whatever was
    /// recorded first in place forever, which is how a wrong address survives
    /// every later correction; clearing on an empty answer is the host saying
    /// its WAN is no longer publicly reachable.
    @Test func hostsExternalAddressOverwritesWhatIsStored() throws {
        var record = HostRecord(name: "GAME-PC",
                                addresses: HostAddresses(local: "192.168.1.43",
                                                         remote: "198.51.100.9"))

        func answer(externalIP: String?) -> ServerInfo {
            ServerInfo(state: "SUNSHINE_SERVER_FREE",
                       appVersion: "7.1.431.0",
                       gfeVersion: nil,
                       pairStatus: 1,
                       serverCodecModeSupport: 0,
                       externalIP: externalIP)
        }

        record.absorb(serverInfo: answer(externalIP: "203.0.113.7"),
                      respondingAddress: "192.168.1.43")
        #expect(record.addresses.remote == "203.0.113.7")

        record.absorb(serverInfo: answer(externalIP: nil),
                      respondingAddress: "192.168.1.43")
        #expect(record.addresses.remote == nil)
    }
}

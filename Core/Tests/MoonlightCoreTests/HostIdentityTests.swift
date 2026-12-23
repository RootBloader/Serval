import Foundation
import Testing
@testable import MoonlightCore

/// One record per machine, holding every address that machine has.
@Suite final class HostIdentityTests {

    // MARK: - Candidate order

    @Test func candidatesAreOrderedBestFirstAndDeduplicated() {
        let addresses = HostAddresses(local: "192.168.1.44", ipv6: "2600::5",
                                      remote: "203.0.113.7", manual: "gamepc",
                                      lastKnownGood: "192.168.1.44")
        // lastKnownGood leads, and does not appear twice just because it is
        // also the local address.
        #expect(addresses.candidates == ["192.168.1.44", "gamepc", "2600::5", "203.0.113.7"])
    }

    @Test func emptyAndBlankAddressesAreNotCandidates() {
        #expect(HostAddresses().candidates.isEmpty)
        #expect(HostAddresses(local: "", manual: "  gamepc").candidates == ["  gamepc"])
        #expect(HostAddresses(local: "10.0.0.8").isEmpty == false)
    }

    // MARK: - Absorbing addresses

    /// A refused add files its address under the record that owns it: into
    /// the empty slot its family belongs in, or into `aliases` when that
    /// slot is taken. Nothing already known is overwritten or repeated.
    @Test func absorbFilesByFamilyAndKeepsWhatDidNotFit() {
        var addresses = HostAddresses(manual: "192.168.1.43")
        addresses.absorb("2001:db8::5")
        addresses.absorb("gamepc")
        addresses.absorb("192.168.1.43")
        #expect(addresses.ipv6 == "2001:db8::5")
        #expect(addresses.manual == "192.168.1.43")
        #expect(addresses.aliases == ["gamepc"])
        #expect(addresses.candidates == ["192.168.1.43", "gamepc", "2001:db8::5"])
        #expect(addresses.identifying.contains("gamepc"))
    }

    /// Merging two records keeps the loser's identifying addresses even when
    /// every slot is taken; only the WAN address stays out, since a whole
    /// LAN shares one.
    @Test func fillBlanksAbsorbsTheLosersLeftoverAddresses() {
        var winner = HostAddresses(local: "192.168.1.43", manual: "gamepc")
        let loser = HostAddresses(local: "192.168.1.21", remote: "203.0.113.9",
                                  manual: "gamepc.lan")
        winner.fillBlanks(from: loser)
        #expect(winner.local == "192.168.1.43")
        #expect(winner.manual == "gamepc")
        #expect(winner.aliases == ["192.168.1.21", "gamepc.lan"])
        #expect(winner.remote == "203.0.113.9")
        #expect(!winner.identifying.contains("203.0.113.9"))
    }

    /// A store written by an older build carries no `aliases` key; it reads as
    /// an empty list, and the current shape round-trips.
    @Test func addressesFromBeforeAliasesStillDecode() throws {
        let legacy = #"{"local":"192.168.1.43","manual":"gamepc"}"#
        let decoded = try JSONDecoder().decode(HostAddresses.self, from: Data(legacy.utf8))
        #expect(decoded.aliases.isEmpty)
        #expect(decoded.candidates == ["192.168.1.43", "gamepc"])

        var current = decoded
        current.absorb("gamepc.lan")
        let data = try JSONEncoder().encode(current)
        let roundTripped = try JSONDecoder().decode(HostAddresses.self, from: data)
        #expect(roundTripped == current)
        #expect(roundTripped.aliases == ["gamepc.lan"])
    }

    /// Discovery records the Bonjour service's instance name and resolved IP,
    /// while a user can type the host's `.local` DNS name. Serverinfo's UUID is
    /// the common identity when none of those strings are equal.
    @Test func serverIdentityMatchesABonjourAliasToItsExistingRecord() {
        let record = HostRecord(name: "GAMING-PC", hostUUID: "uuid-host",
                                addresses: HostAddresses(local: "192.168.1.42"),
                                pairState: .paired)
        #expect(!record.matches(address: "gaming-pc.local"))
        #expect(record.matches(address: "gaming-pc.local",
                               serverInfo: Self.info(uniqueID: "uuid-host")))
        #expect(!record.matches(address: "gaming-pc.local",
                                serverInfo: Self.info(uniqueID: "uuid-other")))
        #expect(record.matches(address: "gaming-pc"))
    }

    // MARK: - Probing

    @Test func probeReturnsTheAddressThatAnswered() async {
        let result = await HostProbe.firstResponding(candidates: ["dead", "alive"]) { address in
            address == "alive" ? Self.info : nil
        }
        #expect(result?.address == "alive")
        #expect(result?.serverInfo == Self.info)
    }

    /// A host is offline only when every address has failed.
    @Test func probeReturnsNilOnlyWhenEveryCandidateFails() async {
        let result = await HostProbe.firstResponding(candidates: ["a", "b", "c"]) { _ in nil }
        #expect(result == nil)

        let empty = await HostProbe.firstResponding(candidates: []) { _ in Self.info }
        #expect(empty == nil)
    }

    /// One dead address must not cost the host its reachability, which is the
    /// whole point of keeping a set.
    @Test func oneLiveAddressAmongDeadOnesIsEnough() async {
        let result = await HostProbe.firstResponding(
            candidates: ["stale-1", "stale-2", "192.168.1.44", "stale-3"]
        ) { address in
            address == "192.168.1.44" ? Self.info : nil
        }
        #expect(result?.address == "192.168.1.44")
    }

    /// The race must not decide which LAN address a host is reached on either.
    /// One machine answers on the address it advertises and on the name typed
    /// in, so the winner used to be scheduling noise, and the winner becomes
    /// `lastKnownGood`, which is the address the next stream connects by. The
    /// advertised LAN address wins now however late it answers, so a host
    /// sitting still stops moving between the two.
    @Test func theAdvertisedLANAddressWinsOverAHandTypedName() async {
        let addresses = HostAddresses(local: "192.168.1.42", manual: "game-pc",
                                      lastKnownGood: "game-pc")
        let result = await HostProbe.firstResponding(
            candidates: addresses.probeOrder,
            preferenceGrace: .milliseconds(500)) { address in
            if address == "game-pc" { return Self.info(uniqueID: "uuid-host") }
            try? await Task.sleep(for: .milliseconds(20))
            return Self.info(uniqueID: "uuid-host")
        }
        #expect(result?.address == "192.168.1.42")
    }

    /// A LAN address that is down does not strand the host on it: preference
    /// only orders the answers, and an address that never answers has none.
    @Test func aSilentLANAddressYieldsToTheOneThatAnswers() async {
        let addresses = HostAddresses(local: "192.168.1.42", manual: "game-pc")
        let result = await HostProbe.firstResponding(
            candidates: addresses.probeOrder,
            preferenceGrace: .milliseconds(50)) { address in
            address == "game-pc" ? Self.info(uniqueID: "uuid-host") : nil
        }
        #expect(result?.address == "game-pc")
    }

    /// Both orders hold every address the record knows. They differ only in
    /// what leads: the next request goes to whatever answered last, and the
    /// next race is settled by the LAN address.
    @Test func probeOrderIsTheCandidatesLedByTheLANAddress() {
        let addresses = HostAddresses(local: "192.168.1.42",
                                      ipv6: "2001:db8:1::42",
                                      remote: "203.0.113.7",
                                      manual: "game-pc",
                                      lastKnownGood: "2001:db8:1::42",
                                      aliases: ["game-pc.lan"])
        #expect(addresses.probeOrder.first == "192.168.1.42")
        #expect(addresses.candidates.first == "2001:db8:1::42")
        #expect(addresses.probeOrder.count == addresses.candidates.count)
        #expect(Set(addresses.probeOrder) == Set(addresses.candidates))
    }

    // MARK: - Collapsing duplicates

    /// The common case: the same PC discovered by name and typed in by IP.
    /// Once serverinfo names the machine, the two become one.
    @Test func aManualEntryCollapsesIntoTheMachineAlreadyKnownByName() async throws {
        let directory = try directory()
        let store = HostStore(directory: directory)
        try await store.load()

        let discovered = HostRecord(name: "GAMING-PC", hostUUID: "uuid-host",
                                    addresses: HostAddresses(local: "192.168.1.42"),
                                    pairState: .paired, pinnedServerCertDER: Data([0x01]))
        let typed = HostRecord(name: "192.168.1.42",
                               addresses: HostAddresses(manual: "192.168.1.42"),
                               manuallyAdded: true)
        try await store.upsert(discovered)
        try await store.upsert(typed)
        #expect(await store.all().count == 2)

        let records = try await store.record(serverInfo: Self.info(uniqueID: "uuid-host"),
                                             respondingAddress: "192.168.1.42",
                                             for: typed.id)
        #expect(records.count == 1)

        let survivor = try #require(records.first)
        // The paired half survives, because it holds the pinned certificate.
        #expect(survivor.pairState == .paired)
        #expect(survivor.pinnedServerCertDER == Data([0x01]))
        #expect(survivor.hostUUID == "uuid-host")
        #expect(survivor.name == "GAMING-PC")
        #expect(survivor.manuallyAdded)

        // And the collapse is on disk, not just in memory.
        let reader = HostStore(directory: directory)
        try await reader.load()
        #expect(await reader.all().count == 1)
    }

    /// Two PCs behind one router report the same ExternalIP. Folding them
    /// together on that basis would merge a whole LAN into one entry.
    @Test func hostsSharingAWANAddressAreNotTheSameMachine() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()
        let first = HostRecord(name: "GAMING-PC",
                               addresses: HostAddresses(local: "192.168.1.10", remote: "203.0.113.7"))
        let second = HostRecord(name: "OTHER-PC",
                                addresses: HostAddresses(local: "192.168.1.11", remote: "203.0.113.7"))
        try await store.upsert(first)
        try await store.upsert(second)

        var info = Self.info(uniqueID: "uuid-a")
        info.externalIP = "203.0.113.7"
        let records = try await store.record(serverInfo: info, respondingAddress: "192.168.1.10",
                                             for: first.id)
        #expect(records.count == 2)
        #expect(!HostAddresses(local: "192.168.1.10", remote: "203.0.113.7")
            .intersects(HostAddresses(local: "192.168.1.11", remote: "203.0.113.7")))
    }

    @Test func twoDifferentMachinesAreNotCollapsed() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()
        let first = HostRecord(name: "GAMING-PC", hostUUID: "uuid-a",
                               addresses: HostAddresses(local: "192.168.1.10"))
        let second = HostRecord(name: "OTHER-PC", hostUUID: "uuid-b",
                                addresses: HostAddresses(local: "192.168.1.11"))
        try await store.upsert(first)
        try await store.upsert(second)

        let records = try await store.record(serverInfo: Self.info(uniqueID: "uuid-a"),
                                             respondingAddress: "192.168.1.10",
                                             for: first.id)
        #expect(records.count == 2)
    }

    /// serverinfo is where a host names its own addresses, so the record ends
    /// up knowing the LAN and WAN address without either being typed in.
    @Test func serverInfoFillsTheAddressSetAndRemembersWhatAnswered() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()
        let host = HostRecord(name: "GAMING-PC", addresses: HostAddresses(manual: "gamepc"),
                              manuallyAdded: true)
        try await store.upsert(host)

        var info = Self.info(uniqueID: "uuid-1")
        info.localIP = "192.168.1.42"
        info.externalIP = "203.0.113.7"
        let records = try await store.record(serverInfo: info, respondingAddress: "gamepc",
                                             for: host.id)

        let record = try #require(records.first)
        #expect(record.hostUUID == "uuid-1")
        #expect(record.addresses.local == "192.168.1.42")
        #expect(record.addresses.remote == "203.0.113.7")
        #expect(record.addresses.lastKnownGood == "gamepc")
        // Next launch tries what worked before anything else.
        #expect(record.addresses.candidates.first == "gamepc")
    }

    // MARK: - The v6 race must not decide the bitrate

    /// The IPv4-first preference lives in the probe race, not the store. On a
    /// dual-stack LAN both families answer within microseconds and which wins
    /// is scheduling noise, so a global-v6 answer is held for a grace window
    /// and any other candidate that answers inside it is preferred. A LAN
    /// address that answered a beat late still wins.
    @Test func aLANAnswerInsideTheGraceWindowBeatsAFasterV6() async {
        let result = await HostProbe.firstResponding(
            candidates: ["192.168.1.42", "2001:db8:1::42"],
            preferenceGrace: .milliseconds(500)) { address in
            if HostDiscovery.globalUnicastIPv6(address) != nil {
                return Self.info(uniqueID: "uuid-host")
            }
            try? await Task.sleep(for: .milliseconds(20))
            return Self.info(uniqueID: "uuid-host")
        }
        #expect(result?.address == "192.168.1.42")
    }

    /// A host whose other addresses stay silent reports its global v6 once the
    /// grace window closes. This is the away-from-home case: the stored LAN
    /// address is dead, v6 is the only path, and refusing it would strand
    /// every connection on the dead address while the row shows online.
    @Test func aV6AnswerStandsWhenNothingElseAnswers() async {
        let result = await HostProbe.firstResponding(
            candidates: ["192.168.1.42", "2001:db8:1::42"],
            preferenceGrace: .milliseconds(50)) { address in
            if HostDiscovery.globalUnicastIPv6(address) != nil {
                return Self.info(uniqueID: "uuid-host")
            }
            // The dead v4: never answers inside any window this test runs.
            try? await Task.sleep(for: .seconds(30))
            return nil
        }
        #expect(result?.address == "2001:db8:1::42")
    }

    /// A preferred answer arriving first returns immediately; the grace
    /// window costs nothing on the ordinary LAN refresh.
    ///
    /// Proven by cancellation rather than by a stopwatch. The v6 candidate is
    /// still in flight when the LAN address answers, so a probe that returns
    /// at once leaves it cancelled, and one that waits — for the grace window
    /// or for every candidate — lets it run to completion instead. Reading
    /// `Task.isCancelled` separates those two outcomes with no reference to
    /// how long anything took, which a wall-clock bound cannot do: the earlier
    /// `< 5 s` assertion measured how loaded the machine was, and failed at
    /// 8 s and 16 s against code that was returning in microseconds.
    @Test func aV4AnswerFirstReturnsWithoutWaiting() async {
        let v6Outcome = ProbeOutcome()
        let result = await HostProbe.firstResponding(
            candidates: ["192.168.1.42", "2001:db8:1::42"],
            preferenceGrace: .seconds(30)) { address in
            if HostDiscovery.globalUnicastIPv6(address) != nil {
                // Long enough that the LAN address wins the race on any
                // machine, however busy; the point is that this never
                // finishes on its own.
                try? await Task.sleep(for: .seconds(30))
                await v6Outcome.record(cancelled: Task.isCancelled)
                return Self.info(uniqueID: "uuid-host")
            }
            return Self.info(uniqueID: "uuid-host")
        }
        #expect(result?.address == "192.168.1.42")
        #expect(await v6Outcome.wasCancelled == true)
    }

    /// What survives the probe's preference is what the next connection
    /// should try first, so the store records a global-v6 responder as
    /// `lastKnownGood` even beside a stored LAN address. The store-level veto
    /// this replaces stranded connections on a dead v4 away from home.
    @Test func aGlobalV6ResponderBecomesLastKnownGood() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()
        let host = HostRecord(name: "GAMING-PC",
                              addresses: HostAddresses(local: "192.168.1.42",
                                                       ipv6: "2001:db8:1::42",
                                                       lastKnownGood: "192.168.1.42"))
        try await store.upsert(host)

        let records = try await store.record(serverInfo: Self.info(uniqueID: "uuid-host"),
                                             respondingAddress: "2001:db8:1::42",
                                             for: host.id)
        let record = try #require(records.first)
        #expect(record.addresses.lastKnownGood == "2001:db8:1::42")
        #expect(record.addresses.candidates.first == "2001:db8:1::42")
    }

    /// A v6-only host has nothing else to try first, so its answer updates
    /// `lastKnownGood` the way it always did.
    @Test func aV6OnlyRecordStillRemembersWhatAnswered() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()
        let host = HostRecord(name: "GAMING-PC",
                              addresses: HostAddresses(ipv6: "2001:db8:1::42"))
        try await store.upsert(host)

        let records = try await store.record(serverInfo: Self.info(uniqueID: "uuid-host"),
                                             respondingAddress: "2001:db8:1::42",
                                             for: host.id)
        let record = try #require(records.first)
        #expect(record.addresses.lastKnownGood == "2001:db8:1::42")
    }

    /// The ordinary case is untouched: a v4 answer goes to the front.
    @Test func aV4AnswerStillUpdatesLastKnownGood() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()
        let host = HostRecord(name: "GAMING-PC",
                              addresses: HostAddresses(local: "192.168.1.42",
                                                       ipv6: "2001:db8:1::42",
                                                       lastKnownGood: "2001:db8:1::42"))
        try await store.upsert(host)

        let records = try await store.record(serverInfo: Self.info(uniqueID: "uuid-host"),
                                             respondingAddress: "192.168.1.42",
                                             for: host.id)
        let record = try #require(records.first)
        #expect(record.addresses.lastKnownGood == "192.168.1.42")
    }

    /// A store the race already poisoned fixes itself on load, keeping the
    /// pairing and the pinned certificate, because a paired record is never
    /// rebuilt and would otherwise stay capped forever.
    @Test func loadRepairsALastKnownGoodHoldingAGlobalV6() async throws {
        let directory = try directory()
        let poisoned = HostRecord(name: "GAMING-PC", hostUUID: "uuid-host",
                                  addresses: HostAddresses(local: "192.168.1.42",
                                                           ipv6: "2001:db8:1::42",
                                                           lastKnownGood: "2001:db8:1::42"),
                                  pairState: .paired, pinnedServerCertDER: Data([0x30, 0x82]))
        let writer = HostStore(directory: directory)
        try await writer.upsert(poisoned)

        let reader = HostStore(directory: directory)
        try await reader.load()
        let record = try #require(await reader.all().first)
        #expect(record.addresses.lastKnownGood == "192.168.1.42")
        #expect(record.addresses.ipv6 == "2001:db8:1::42")
        #expect(record.addresses.scope == .local)
        #expect(record.pairState == .paired)
        #expect(record.pinnedServerCertDER == Data([0x30, 0x82]))

        // And the repair is on disk, so the next load has nothing to fix.
        let again = HostStore(directory: directory)
        try await again.load()
        #expect(try #require(await again.all().first).addresses.lastKnownGood == "192.168.1.42")
    }

    /// A manually added host can be poisoned the same way while carrying no
    /// `local` at all (Sunshine answers `LocalIP` with a loopback over native
    /// IPv6, which the store refuses). The repair falls back to the
    /// hand-typed address, not only `local`.
    @Test func loadRepairsAManualOnlyRecordToTheHandTypedAddress() async throws {
        let directory = try directory()
        let poisoned = HostRecord(name: "gamepc",
                                  addresses: HostAddresses(ipv6: "2001:db8:1::42",
                                                           manual: "gamepc",
                                                           lastKnownGood: "2001:db8:1::42"),
                                  manuallyAdded: true)
        let writer = HostStore(directory: directory)
        try await writer.upsert(poisoned)

        let reader = HostStore(directory: directory)
        try await reader.load()
        let record = try #require(await reader.all().first)
        #expect(record.addresses.lastKnownGood == "gamepc")
        #expect(record.addresses.ipv6 == "2001:db8:1::42")
        #expect(record.addresses.scope == .local)
    }

    /// A v6-only record's `lastKnownGood` is correct as stored; the repair
    /// must not blank it or invent a LAN address.
    @Test func loadLeavesAV6OnlyRecordAlone() async throws {
        let directory = try directory()
        let v6Only = HostRecord(name: "GAMING-PC",
                                addresses: HostAddresses(ipv6: "2001:db8:1::42",
                                                         lastKnownGood: "2001:db8:1::42"),
                                pairState: .paired, pinnedServerCertDER: Data([0xCA, 0xFE]))
        let writer = HostStore(directory: directory)
        try await writer.upsert(v6Only)

        let reader = HostStore(directory: directory)
        try await reader.load()
        let record = try #require(await reader.all().first)
        #expect(record.addresses.lastKnownGood == "2001:db8:1::42")
    }

    @Test func newRecordsRoundTripThroughTheCurrentShape() throws {
        let record = HostRecord(name: "GAMING-PC", hostUUID: "uuid-1",
                                addresses: HostAddresses(local: "192.168.1.42",
                                                         remote: "203.0.113.7",
                                                         lastKnownGood: "192.168.1.42"),
                                pairState: .paired, pinnedServerCertDER: Data([0xFF]))
        let data = try JSONEncoder().encode([record])
        #expect(try JSONDecoder().decode([HostRecord].self, from: data) == [record])
    }

    @Test func serverInfoUpdatesLocalAddressOnLeaseChangeAndIgnoresLoopback() {
        var record = HostRecord(name: "GAMING-PC",
                                addresses: HostAddresses(local: "192.168.1.42"))

        var leaseChange = Self.info(uniqueID: "uuid-1")
        leaseChange.localIP = "192.168.1.99"
        let updated = record.absorb(serverInfo: leaseChange, respondingAddress: "192.168.1.99")
        #expect(updated)
        #expect(record.addresses.local == "192.168.1.99")

        var ipv6Answer = Self.info(uniqueID: "uuid-1")
        ipv6Answer.localIP = "127.0.0.1"
        _ = record.absorb(serverInfo: ipv6Answer, respondingAddress: "fe80::1%en0")
        #expect(record.addresses.local == "192.168.1.99")
    }

    // MARK: - Helpers

    static let info = ServerInfo(state: "SUNSHINE_SERVER_FREE", appVersion: "7.1.431.0",
                                 gfeVersion: nil, pairStatus: 1,
                                 serverCodecModeSupport: 259)

    static func info(uniqueID: String) -> ServerInfo {
        var info = Self.info
        info.uniqueID = uniqueID
        return info
    }

    /// Swift Testing builds one instance per test, so deinit runs after each
    /// test and removes the directories that test created.
    private var scratch: [URL] = []

    deinit {
        for url in scratch {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func directory() throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "serval-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratch.append(url)
        return url
    }
}

/// How a probe ended, recorded from inside the `Sendable` closure the task
/// group runs it on. `wasCancelled` stays nil when the probe never finished at
/// all, which is a different failure from finishing uncancelled.
private actor ProbeOutcome {
    private(set) var wasCancelled: Bool?
    func record(cancelled: Bool) { wasCancelled = cancelled }
}

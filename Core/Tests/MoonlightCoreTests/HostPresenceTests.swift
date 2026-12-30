import Foundation
import Testing
@testable import MoonlightCore

/// Which machines belong on the Discoverable list, and which host each
/// advertisement is about. Time is passed in, so nothing here waits.
@Suite struct HostPresenceTests {
    private let start = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant {
        start.advanced(by: .milliseconds(Int(seconds * 1000)))
    }

    private static func info(_ uuid: String, _ hostname: String) -> ServerInfo {
        ServerInfo(state: "SUNSHINE_SERVER_FREE", appVersion: "7.1.431.0", gfeVersion: nil,
                   pairStatus: 0, serverCodecModeSupport: 259, uniqueID: uuid, hostname: hostname)
    }

    private static func advert(_ name: String, _ addresses: [String],
                               complete: Bool = true) -> DiscoveredHost {
        DiscoveredHost(name: name, addresses: addresses, complete: complete)!
    }

    /// One advertised machine that has answered.
    private func answering(_ name: String = "GAMING-PC", uuid: String = "uuid-1",
                           at address: String = "192.168.1.42") -> (HostPresence, UUID) {
        var presence = HostPresence()
        let id = presence.ingest([Self.advert(name, [address])], at: start)[0]
        presence.answered(id, serverInfo: Self.info(uuid, name), at: address)
        return (presence, id)
    }

    // MARK: - Arriving

    @Test func aMachineAppearsWhenItAnswersAndNotBefore() {
        var presence = HostPresence()
        let ask = presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: start)
        #expect(ask.count == 1)
        #expect(presence.discoverable().isEmpty)
        #expect(presence.pollable.map(\.id) == ask)

        presence.answered(ask[0], serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        #expect(presence.discoverable().map(\.name) == ["GAMING-PC"])
        #expect(presence.discoverable().map(\.id) == ask)
    }

    /// One machine that never answers used to hold back the whole list.
    @Test func aSilentMachineDoesNotHoldBackTheOthers() {
        var presence = HostPresence()
        let ask = presence.ingest([Self.advert("ASLEEP", ["192.168.1.9"]),
                                   Self.advert("GAMING-PC", ["192.168.1.42"])], at: start)
        presence.answered(ask[1], serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        presence.missed(ask[0])
        #expect(presence.discoverable().map(\.name) == ["GAMING-PC"])
    }

    @Test func theSameNewsTwiceAsksNobody() {
        var presence = HostPresence()
        let hosts = [Self.advert("GAMING-PC", ["192.168.1.42"])]
        #expect(presence.ingest(hosts, at: start).count == 1)
        #expect(presence.ingest(hosts, at: at(1)).isEmpty)
    }

    @Test func aMachineOnAnotherCaracalVersionIsShown() {
        var presence = HostPresence()
        let id = presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: start)[0]
        presence.answeredIncompatibly(id)
        #expect(presence.discoverable().map(\.id) == [id])
    }

    // MARK: - Not answering

    @Test func aMachineThatNeverAnswersIsReportedAfterFifteenSeconds() {
        var presence = HostPresence()
        let id = presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: start)[0]
        presence.missed(id)
        #expect(presence.unanswered(at: at(20)).isEmpty, "one miss is not a verdict")
        presence.missed(id)
        #expect(presence.unanswered(at: at(14)).isEmpty)
        #expect(presence.unanswered(at: at(15)).map(\.name) == ["GAMING-PC"])
        #expect(presence.discoverable().isEmpty)

        presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        #expect(presence.unanswered(at: at(20)).isEmpty)
        #expect(presence.discoverable().map(\.id) == [id], "the same row, so it stays selected")
    }

    @Test func aHiddenMachineStaysHiddenUntilItAnswers() {
        var presence = HostPresence()
        let id = presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: start)[0]
        presence.missed(id)
        presence.missed(id)
        presence.hide(id)
        presence.missed(id)
        #expect(presence.unanswered(at: at(20)).isEmpty)
        #expect(presence.pollable.map(\.id) == [id])
        presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        #expect(presence.discoverable().map(\.id) == [id])
    }

    @Test func aMachineThatStopsAdvertisingIsNoLongerReported() {
        var presence = HostPresence()
        let id = presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: start)[0]
        presence.missed(id)
        presence.missed(id)
        #expect(presence.unanswered(at: at(20)).count == 1)
        _ = presence.ingest([], at: at(21))
        presence.missed(id)
        presence.prune(at: at(23))
        #expect(presence.unanswered(at: at(23)).map(\.id) == [id], "a gap this short is a blip")
        presence.prune(at: at(24))
        #expect(presence.unanswered(at: at(24)).isEmpty)
    }

    /// The gap doesn't start the fifteen seconds over, which would take the row
    /// away for that long.
    @Test func aBriefGapKeepsAMachineThatNeverAnswersOnTheList() {
        var presence = HostPresence()
        let adverts = [Self.advert("GAMING-PC", ["192.168.1.42"])]
        let id = presence.ingest(adverts, at: start)[0]
        presence.missed(id)
        presence.missed(id)
        _ = presence.ingest([], at: at(20))
        _ = presence.ingest(adverts, at: at(22))
        #expect(presence.unanswered(at: at(22)).map(\.id) == [id])
    }

    /// Nothing ties the advertisement to the stored host until it answers, but
    /// the name is enough not to list a sleeping PC twice.
    @Test(arguments: ["GAMING-PC", "Living Room"])
    func aStoredHostThatIsAsleepIsNotAlsoNotAnswering(_ name: String) {
        var stored = HostRecord(name: name, hostUUID: "uuid-1", pairState: .paired)
        stored.reportedName = "gaming-pc"
        var presence = HostPresence()
        let ask = presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"]),
                                   Self.advert("OTHER-PC", ["192.168.1.9"])], at: start)
        for id in ask + ask { presence.missed(id) }
        presence.settleOwnership(among: [stored], answering: [])
        #expect(presence.unanswered(at: at(20), besides: [stored]).map(\.name) == ["OTHER-PC"])
    }

    // MARK: - Leaving

    /// A sleeping PC stays in the Bonjour cache for up to 75 minutes.
    @Test func aMachineThatGoesToSleepLeavesAndComesBack() {
        var (presence, id) = answering()
        presence.missed(id)
        #expect(presence.discoverable().isEmpty)
        #expect(presence.unanswered(at: at(60)).isEmpty, "asleep is not a firewall problem")
        #expect(presence.pollable.map(\.id) == [id])

        presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        #expect(presence.discoverable().map(\.id) == [id])
    }

    @Test func aMachineThatShutsDownIsAskedAtOnceAndLeavesWhenItIsSilent() {
        var (presence, id) = answering()
        #expect(presence.ingest([], at: at(5)) == [id])
        #expect(presence.discoverable().map(\.id) == [id])
        presence.missed(id)
        #expect(presence.discoverable().isEmpty)
        #expect(!presence.contains(id))
    }

    /// A Wi-Fi roam withdraws every advertisement and brings them back.
    @Test func aBriefBonjourGapKeepsTheSameRow() {
        var (presence, id) = answering()
        _ = presence.ingest([], at: at(5))
        presence.prune(at: at(7))
        #expect(presence.discoverable().map(\.id) == [id])
        #expect(presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: at(7)).isEmpty)
        #expect(presence.discoverable().map(\.id) == [id])
    }

    @Test func aMachineThatLeavesAndReturnsIsTheSameRow() {
        var (presence, id) = answering()
        _ = presence.ingest([], at: at(5))
        presence.missed(id)
        #expect(presence.discoverable().isEmpty)

        let ask = presence.ingest([Self.advert("GAMING-PC", ["192.168.1.77"])], at: at(300))
        #expect(ask == [id])
        #expect(presence.discoverable().isEmpty, "it has to answer again first")
        presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.77")
        #expect(presence.discoverable().map(\.id) == [id])
    }

    /// The id went to the stored list, so a row can't have it too.
    @Test func aRowNeverReturnsWithAStoredHostsID() {
        var (presence, id) = answering()
        _ = presence.ingest([], at: at(5))
        presence.missed(id)
        presence.settleOwnership(among: [HostRecord(id: id, name: "GAMING-PC")], answering: [])
        #expect(presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: at(9)) != [id])
    }

    /// Rows are frozen while this Mac has no network. Bonjour then needs a
    /// moment to hear everyone again.
    @Test func machinesGetTimeToBeHeardAgainAfterThisMacsNetworkReturns() {
        var presence = HostPresence()
        let adverts = [Self.advert("GAMING-PC", ["192.168.1.42"])]
        let id = presence.ingest(adverts, at: start)[0]
        presence.missed(id)
        presence.missed(id)
        _ = presence.ingest([], at: at(20))
        presence.networkReturned(at: at(28))
        presence.prune(at: at(30))
        #expect(presence.unanswered(at: at(30)).map(\.id) == [id])
        presence.prune(at: at(31))
        #expect(!presence.contains(id))
    }

    /// Some routers stop passing multicast after a while. The PC is still there.
    @Test func aMachineThatStillAnswersStaysWithoutItsAdvertisement() {
        var (presence, id) = answering()
        _ = presence.ingest([], at: at(5))
        presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        presence.prune(at: at(600))
        #expect(presence.discoverable().map(\.id) == [id])
    }

    @Test func aRowBeingPairedIsHeld() {
        var (presence, id) = answering()
        _ = presence.ingest([], at: at(5))
        presence.missed(id, holding: id)
        presence.prune(at: at(60), holding: id)
        #expect(presence.discoverable(holding: id).map(\.id) == [id])
        presence.prune(at: at(61))
        #expect(!presence.contains(id))
    }

    // MARK: - Changing

    @Test func aNewAddressIsAskedAndReplacesTheOldOne() {
        var (presence, id) = answering()
        #expect(presence.ingest([Self.advert("GAMING-PC", ["192.168.1.77"])], at: at(5)) == [id])
        #expect(presence.addresses(for: id) == ["192.168.1.77"])
        // Unproven until something answers there, so no stored host learns it.
        #expect(presence.identified.isEmpty)

        presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.77")
        #expect(presence.discoverable()[0].addresses.candidates == ["192.168.1.77"])
        #expect(presence.identified.map(\.addresses) == [["192.168.1.77"]])
    }

    @Test func turningIPv6OffClearsTheAddressFromTheRow() {
        var presence = HostPresence()
        let both = ["192.168.1.42", "2001:db8:1:1::1"]
        let id = presence.ingest([Self.advert("GAMING-PC", both)], at: start)[0]
        presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        #expect(presence.discoverable()[0].addresses.ipv6 == "2001:db8:1:1::1")

        #expect(presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: at(5)).isEmpty)
        #expect(presence.discoverable()[0].addresses.ipv6 == nil)
    }

    @Test func aRenamedPCKeepsItsRow() {
        var (presence, id) = answering("OLD-NAME")
        let newcomer = presence.ingest([Self.advert("NEW-NAME", ["192.168.1.42"])], at: at(5))
            .first { $0 != id }!
        let filed = presence.answered(newcomer, serverInfo: Self.info("uuid-1", "NEW-NAME"),
                                      at: "192.168.1.42")
        #expect(filed == id)
        #expect(presence.discoverable().map(\.id) == [id])
        #expect(presence.discoverable().map(\.name) == ["NEW-NAME"])
    }

    /// The old name of a renamed PC lingers in the Bonjour cache.
    @Test func aRenamedPCKeepsItsRowWhileTheOldNameLingers() {
        var (presence, id) = answering("OLD-NAME")
        let newcomer = presence.ingest([Self.advert("OLD-NAME", ["192.168.1.42"]),
                                        Self.advert("NEW-NAME", ["192.168.1.42"])], at: at(5))[0]
        let filed = presence.answered(newcomer, serverInfo: Self.info("uuid-1", "NEW-NAME"),
                                      at: "192.168.1.42")
        #expect(filed == id)
        #expect(presence.discoverable().map(\.name) == ["NEW-NAME"])

        // The leftover is asked too, and stays off the list.
        presence.answered(newcomer, serverInfo: Self.info("uuid-1", "NEW-NAME"), at: "192.168.1.42")
        #expect(presence.discoverable().map(\.id) == [id])
    }

    /// An offline PC's advertisement points at an address another PC has now.
    @Test func aLeftoverAdvertisementIsNotASecondRow() {
        var presence = HostPresence()
        let ask = presence.ingest([Self.advert("GONE", ["192.168.1.42"]),
                                   Self.advert("GAMING-PC", ["192.168.1.42"])], at: start)
        for id in ask {
            presence.answered(id, serverInfo: Self.info("uuid-1", "GAMING-PC"), at: "192.168.1.42")
        }
        #expect(presence.discoverable().map(\.name) == ["GAMING-PC"])
        #expect(presence.identified.map(\.name) == ["GAMING-PC"])

        // The PC it was for wakes up at a new address, and is its own row.
        let back = presence.ingest([Self.advert("GONE", ["192.168.1.50"]),
                                    Self.advert("GAMING-PC", ["192.168.1.42"])], at: at(60))
        #expect(back.count == 1)
        presence.answered(back[0], serverInfo: Self.info("uuid-2", "GONE"), at: "192.168.1.50")
        #expect(presence.discoverable().map(\.name) == ["GAMING-PC", "GONE"])
    }

    // MARK: - Stored hosts

    @Test func aStoredHostIsNeverASecondRow() {
        let stored = HostRecord(name: "GAMING-PC", hostUUID: "uuid-1", pairState: .paired)
        var (presence, id) = answering()
        presence.settleOwnership(among: [stored], answering: [stored.id])
        #expect(presence.discoverable().isEmpty)
        #expect(presence.owner(of: id) == stored.id)
        #expect(presence.pollable.isEmpty, "the stored host is what gets polled")
        #expect(presence.identified.map(\.hostUUID) == ["uuid-1"])
    }

    /// A stored PC's row changes when the PC says so, not at the next poll.
    @Test func aStoredHostIsAskedWhenItsAdvertisementGoesAndReturns() {
        let stored = HostRecord(name: "GAMING-PC", hostUUID: "uuid-1", pairState: .paired)
        var (presence, _) = answering()
        presence.settleOwnership(among: [stored], answering: [stored.id])
        #expect(presence.ingest([], at: at(5)) == [stored.id])
        #expect(presence.ingest([Self.advert("GAMING-PC", ["192.168.1.42"])], at: at(6))
                == [stored.id])
    }

    @Test func pairingMovesTheRowAndLeavesOneIDPerMachine() {
        var (presence, id) = answering()
        var paired = presence.discoverable()[0]
        paired.pairState = .paired
        presence.settleOwnership(among: [paired], answering: [paired.id])
        #expect(presence.discoverable().isEmpty)
        #expect(!presence.contains(id), "the id belongs to the stored host now")
    }

    @Test func removingAHostThatIsOnlineGivesItsRowBack() {
        let stored = HostRecord(name: "GAMING-PC", hostUUID: "uuid-1", pairState: .paired)
        var (presence, _) = answering()
        presence.settleOwnership(among: [stored], answering: [stored.id])
        presence.settleOwnership(among: [], answering: [stored.id])
        #expect(presence.discoverable().map(\.name) == ["GAMING-PC"])
        #expect(presence.discoverable().map(\.id) != [stored.id])
    }

    @Test func removingAHostThatIsAsleepShowsNothing() {
        let stored = HostRecord(name: "GAMING-PC", hostUUID: "uuid-1", pairState: .paired)
        var (presence, id) = answering()
        presence.settleOwnership(among: [stored], answering: [])
        presence.settleOwnership(among: [], answering: [])
        presence.missed(id)
        presence.missed(id)
        #expect(presence.discoverable().isEmpty)
        #expect(presence.unanswered(at: at(60)).isEmpty)
        #expect(presence.pollable.map(\.id) == [id], "it is asked, so it returns when it wakes")
    }

    /// A reinstalled PC answers with a new uuid under its old name. It isn't
    /// some other PC to the record it used to be.
    @Test func aPCIsNotAnotherMachineToItself() {
        let (presence, _) = answering("GAMING-PC", uuid: "uuid-new")
        #expect(!presence.hasOtherMachine(uuid: "uuid-new", besides: ["gaming-pc", nil]))
        #expect(!presence.hasOtherMachine(uuid: "uuid-new", besides: ["Basement", "GAMING-PC"]))
        #expect(presence.hasOtherMachine(uuid: "uuid-new", besides: ["OTHER-PC", nil]))
    }
}

/// What a live advertisement may change on a record.
@Suite struct HostAdvertisementTests {
    private func advert(_ addresses: [String], complete: Bool = true) -> DiscoveredHost {
        DiscoveredHost(name: "GAMING-PC", addresses: addresses, complete: complete,
                       hostUUID: "uuid-1")!
    }

    private func record(_ addresses: HostAddresses) -> HostRecord {
        HostRecord(name: "GAMING-PC", hostUUID: "uuid-1", addresses: addresses, pairState: .paired)
    }

    /// IPv6 was turned off on the router. The address stayed on record, and on
    /// screen, for good.
    @Test func anIPv6AddressTheHostNoLongerHasIsCleared() {
        var host = record(HostAddresses(local: "192.168.1.42", ipv6: "2001:db8::1",
                                        lastKnownGood: "2001:db8::1",
                                        aliases: ["2001:db8::2", "gaming-pc.example.com"]))
        let changed = host.apply(advert(["192.168.1.42", "fd12:3456::1"]))
        #expect(changed)
        #expect(host.addresses.ipv6 == nil)
        #expect(host.addresses.aliases == ["gaming-pc.example.com"])
        #expect(host.addresses.lastKnownGood == "192.168.1.42")
    }

    /// The two families arrive separately, so "no IPv6 yet" isn't "no IPv6".
    @Test func anIncompleteAdvertisementClearsNothing() {
        var host = record(HostAddresses(local: "192.168.1.42", ipv6: "2001:db8::1"))
        let changed = host.apply(advert(["192.168.1.42"], complete: false))
        #expect(!changed)
        #expect(host.addresses.ipv6 == "2001:db8::1")
    }

    @Test func anAddressTheUserTypedIsNeverCleared() {
        var host = record(HostAddresses(local: "192.168.1.42", manual: "2001:db8::9",
                                        lastKnownGood: "2001:db8::9"))
        host.apply(advert(["192.168.1.42"]))
        #expect(host.addresses.manual == "2001:db8::9")
        #expect(host.addresses.lastKnownGood == "2001:db8::9")
    }

    /// Windows rotates its privacy address. The stored one stays while the
    /// host still has it, so the file isn't rewritten for each new one.
    @Test func anIPv6AddressThatIsStillAdvertisedStays() {
        var host = record(HostAddresses(local: "192.168.1.42", ipv6: "2001:db8::5"))
        var changed = host.apply(advert(["192.168.1.42", "2001:db8::1", "2001:db8::5"]))
        #expect(!changed)
        changed = host.apply(advert(["192.168.1.42", "2001:db8::1"]))
        #expect(changed)
        #expect(host.addresses.ipv6 == "2001:db8::1")
    }

    /// After a new lease the IPv6 records can be heard first. An IPv6 address
    /// must not take the LAN slot for good.
    @Test func ipv4KeepsTheLANSlotThroughANewLease() {
        var host = record(HostAddresses(local: "192.168.1.42"))
        host.apply(advert(["fd12:3456::1"], complete: false))
        #expect(host.addresses.local == "192.168.1.42")
        host.apply(advert(["fd12:3456::1"], complete: true))
        #expect(host.addresses.local == "fd12:3456::1")
        host.apply(advert(["192.168.1.77", "fd12:3456::1"]))
        #expect(host.addresses.local == "192.168.1.77")
    }

    /// A PC on Ethernet and Wi-Fi advertises both. The one on record stays.
    @Test func aSecondAdapterDoesNotReplaceTheFirst() {
        var host = record(HostAddresses(local: "192.168.1.50"))
        let changed = host.apply(advert(["192.168.1.42", "192.168.1.50"]))
        #expect(!changed)
    }

    @Test func theHostsOwnNameWinsOverTheAdvertisedOne() {
        var host = HostRecord(discovered: advert(["192.168.1.42"]))
        var info = HostIdentityTests.info(uniqueID: "uuid-1")
        info.hostname = "GAMING-PC"
        host.absorb(serverInfo: info, respondingAddress: "192.168.1.42")
        // Bonjour adds a number when two services share a name.
        host.apply(DiscoveredHost(name: "GAMING-PC (2)", host: "192.168.1.42", hostUUID: "uuid-1"))
        #expect(host.name == "GAMING-PC")
        info.hostname = "RENAMED-PC"
        host.absorb(serverInfo: info, respondingAddress: "192.168.1.42")
        #expect(host.name == "RENAMED-PC")
    }

    @Test func aHostAddedByAddressFollowsRenamesAndAChosenNameDoesNot() {
        var info = HostIdentityTests.info(uniqueID: "uuid-1")
        info.hostname = "GAMING-PC"
        var typed = HostRecord(name: "192.168.1.42", addresses: HostAddresses(manual: "192.168.1.42"),
                               manuallyAdded: true)
        var named = typed
        named.name = "Basement"
        for hostname in ["GAMING-PC", "RENAMED-PC"] {
            info.hostname = hostname
            typed.absorb(serverInfo: info, respondingAddress: "192.168.1.42")
            named.absorb(serverInfo: info, respondingAddress: "192.168.1.42")
            #expect(typed.name == hostname)
        }
        #expect(named.name == "Basement")
    }

    @Test func addressesAreRankedForTheLANFirst() {
        let ranked = advert(["2001:db8::1", "fe80::1%en0", "fd12:3456::1", "169.254.7.7",
                             "192.168.1.42", "192.168.1.42"])
        #expect(ranked.addresses == ["192.168.1.42", "169.254.7.7", "fd12:3456::1",
                                     "fe80::1%en0", "2001:db8::1"])
        #expect(ranked.host == "192.168.1.42")
        #expect(ranked.ipv6 == "2001:db8::1")
        #expect(DiscoveredHost(name: "GAMING-PC", addresses: [], complete: true) == nil)
    }
}

@Suite struct HostPollPolicyTests {
    @Test func oneMissIsForgivenAndTwoAreNot() {
        #expect(HostPollPolicy.forgives(misses: 1, sinceAnswer: .seconds(3)))
        #expect(!HostPollPolicy.forgives(misses: 2, sinceAnswer: .seconds(5)))
    }

    /// A host polled every 10 seconds with a 4 second timeout is still recent.
    @Test func theSlowestPollIsWithinTheAnswerLifetime() {
        #expect(HostPollPolicy.otherInterval + .seconds(NvHTTPClient.statusPollTimeout)
                < HostPollPolicy.answerLifetime)
    }

    @Test func anOldAnswerForgivesNothing() {
        #expect(!HostPollPolicy.forgives(misses: 1, sinceAnswer: .seconds(3600)))
        #expect(!HostPollPolicy.forgives(misses: 1, sinceAnswer: nil))
    }

    @Test func theLANAddressIsAskedAlone() {
        #expect(!HostPollPolicy.shouldAskEverywhere(
            known: "192.168.1.42", candidates: ["192.168.1.42", "203.0.113.7", "2001:db8::1"],
            sinceLast: nil))
    }

    @Test(arguments: ["203.0.113.7", "2001:db8::1"])
    func aHostReachedTheLongWayIsAskedEverywhereEvery30Seconds(_ known: String) {
        let candidates = ["192.168.1.42", "203.0.113.7", "2001:db8::1"]
        #expect(HostPollPolicy.shouldAskEverywhere(known: known, candidates: candidates,
                                                   sinceLast: nil))
        #expect(!HostPollPolicy.shouldAskEverywhere(known: known, candidates: candidates,
                                                    sinceLast: .seconds(29)))
        #expect(HostPollPolicy.shouldAskEverywhere(known: known, candidates: candidates,
                                                   sinceLast: .seconds(30)))
    }
}

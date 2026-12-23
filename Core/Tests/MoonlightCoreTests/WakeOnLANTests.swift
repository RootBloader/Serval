import Foundation
import Testing
@testable import MoonlightCore

/// Wake-on-LAN: the magic packet's bytes, the MAC surviving a round trip through
/// the store, and when a wake is offered.
@Suite final class WakeOnLANTests {

    // MARK: - Magic packet

    /// The packet is six 0xFF bytes then the MAC sixteen times: 102 bytes whose
    /// every byte is pinned for a known address.
    @Test func magicPacketHasTheRightBytesForAKnownMAC() throws {
        let packet = try #require(WakeOnLAN.magicPacket(for: "AB:CD:EF:12:34:56"))
        #expect(packet.count == 102)

        let bytes = [UInt8](packet)
        #expect(Array(bytes[0..<6]) == [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])

        let mac: [UInt8] = [0xAB, 0xCD, 0xEF, 0x12, 0x34, 0x56]
        for repetition in 0..<16 {
            let start = 6 + repetition * 6
            #expect(Array(bytes[start..<(start + 6)]) == mac)
        }
    }

    @Test func magicPacketAcceptsHyphenAndBareForms() {
        let colon = WakeOnLAN.magicPacket(for: "AB:CD:EF:12:34:56")
        let hyphen = WakeOnLAN.magicPacket(for: "AB-CD-EF-12-34-56")
        let bare = WakeOnLAN.magicPacket(for: "abcdef123456")
        #expect(colon == hyphen)
        #expect(colon == bare)
    }

    @Test(arguments: [
        "AB:CD:EF:12:34",        // five octets
        "AB:CD:EF:12:34:56:78",  // seven octets
        "GG:CD:EF:12:34:56",     // not hex
        "AB:CD:EF:12:345:6",     // three-digit octet
        "",
        "not a mac",
    ])
    func malformedMACsProduceNoPacket(_ input: String) {
        #expect(WakeOnLAN.magicPacket(for: input) == nil)
        #expect(WakeOnLAN.parseMAC(input) == nil)
    }

    // MARK: - Normalization

    @Test func normalizationUppercasesAndPadsToCanonicalForm() {
        #expect(WakeOnLAN.normalizedMAC("ab:cd:ef:12:34:56") == "AB:CD:EF:12:34:56")
        // The ARP table strips leading zeros: "0:1e:6:..." has to widen back.
        #expect(WakeOnLAN.normalizedMAC("0:1e:6:a:b:c") == "00:1E:06:0A:0B:0C")
        #expect(WakeOnLAN.normalizedMAC("garbage") == nil)
    }

    @Test func reportedMACNormalizesRealOnesAndRejectsZeroAndGarbage() {
        // The host's serverinfo MAC is the primary wake source. A real one
        // normalizes; the all-zero placeholder Sunshine can send, and anything
        // unparseable, read as absent so capture falls back to the ARP table.
        #expect(WakeOnLAN.reportedMAC("a8:5e:45:00:11:22") == "A8:5E:45:00:11:22")
        #expect(WakeOnLAN.reportedMAC("00:00:00:00:00:00") == nil)
        #expect(WakeOnLAN.reportedMAC("not a mac") == nil)
        #expect(WakeOnLAN.reportedMAC(nil) == nil)
    }

    // MARK: - Broadcast address

    @Test func broadcastAddressIsTheSlash24() {
        #expect(WakeOnLAN.broadcastAddress(forIPv4: "192.168.1.42") == "192.168.1.255")
        #expect(WakeOnLAN.broadcastAddress(forIPv4: "10.0.0.8") == "10.0.0.255")
        // A zoned literal still yields a usable broadcast.
        #expect(WakeOnLAN.broadcastAddress(forIPv4: "192.168.1.42%en0") == "192.168.1.255")
    }

    @Test(arguments: ["gamepc", "fe80::1", "gaming-pc.local", "1.2.3", "1.2.3.4.5", "999.1.1.1"])
    func broadcastAddressRejectsNonIPv4(_ input: String) {
        #expect(WakeOnLAN.broadcastAddress(forIPv4: input) == nil)
    }

    @Test func destinationsCoverWakeAndCaracalPorts() {
        let destinations = WakeOnLAN.destinations(
            hostAddresses: ["gaming-pc.local"],
            broadcastAddresses: ["255.255.255.255", "192.168.50.255"])

        let ports = Set(destinations
            .filter { $0.address == "gaming-pc.local" }
            .map(\.port))
        #expect(ports == [9, 47009, 9411, 9412, 9413, 9414, 9415])
        #expect(destinations.contains(.init(address: "255.255.255.255", port: 9)))
        #expect(destinations.contains(.init(address: "192.168.50.255", port: 9415)))
    }

    @Test func destinationsAreDeduplicated() {
        let destinations = WakeOnLAN.destinations(
            hostAddresses: ["192.168.1.43", "192.168.1.43"],
            broadcastAddresses: ["192.168.1.255", "192.168.1.255"])
        #expect(destinations.count == 14)
        #expect(Set(destinations).count == destinations.count)
    }

    /// A sleeping host's name does not resolve, and `getaddrinfo` waits out the
    /// resolver's timeout for it on every port. The broadcasts and the literal
    /// addresses must not queue behind those waits.
    @Test func literalIPv4DestinationsGoOutBeforeNamesThatNeedALookup() {
        let all = WakeOnLAN.destinations(
            hostAddresses: ["gaming-pc.local", "192.168.1.43", "2001:db8::43"],
            broadcastAddresses: ["255.255.255.255"])
        let ordered = WakeOnLAN.numericFirst(all)

        #expect(ordered.count == all.count)
        #expect(Set(ordered) == Set(all))
        let literalCount = all.filter { $0.address == "192.168.1.43" || $0.address == "255.255.255.255" }.count
        #expect(ordered.prefix(literalCount).allSatisfy {
            $0.address == "192.168.1.43" || $0.address == "255.255.255.255"
        })
        // Each group keeps the order it arrived in.
        #expect(ordered.prefix(literalCount).map(\.address).first == "192.168.1.43")
        #expect(ordered.dropFirst(literalCount).first?.address == "gaming-pc.local")
    }

    // MARK: - Offer predicate

    private func host(paired: Bool, mac: String?) -> HostRecord {
        HostRecord(name: "GAMING-PC",
                   addresses: HostAddresses(local: "192.168.1.42"),
                   pairState: paired ? .paired : .unpaired,
                   pinnedServerCertDER: paired ? Data([0x01]) : nil,
                   mac: mac)
    }

    /// An offline paired host with a MAC offers wake; the same host without a
    /// MAC does not.
    @Test func offlineHostWithAMACOffersWakeAndOneWithoutDoesNot() {
        let withMAC = host(paired: true, mac: "AB:CD:EF:12:34:56")
        let withoutMAC = host(paired: true, mac: nil)
        #expect(WakeOnLAN.shouldOffer(for: withMAC, isReachable: false))
        #expect(!WakeOnLAN.shouldOffer(for: withoutMAC, isReachable: false))
    }

    @Test func aReachableHostNeverOffersWake() {
        let reachable = host(paired: true, mac: "AB:CD:EF:12:34:56")
        #expect(!WakeOnLAN.shouldOffer(for: reachable, isReachable: true))
    }

    @Test func anUnpairedHostNeverOffersWake() {
        let unpaired = host(paired: false, mac: "AB:CD:EF:12:34:56")
        #expect(!WakeOnLAN.shouldOffer(for: unpaired, isReachable: false))
    }

    @Test func anEmptyMACIsNoMAC() {
        let blank = host(paired: true, mac: "")
        #expect(!WakeOnLAN.shouldOffer(for: blank, isReachable: false))
    }

    // MARK: - Store round trip

    /// A captured MAC has to survive a relaunch, or a host that goes to sleep
    /// loses the one field that could wake it.
    @Test func theMACRoundTripsThroughTheStore() async throws {
        let directory = try directory()
        let record = HostRecord(name: "GAMING-PC", hostUUID: "uuid-w",
                                addresses: HostAddresses(local: "192.168.1.42"), port: 47989,
                                pairState: .paired, pinnedServerCertDER: Data([0xAB]),
                                mac: "AB:CD:EF:12:34:56")
        let seeded = HostStore(directory: directory)
        try await seeded.load()
        try await seeded.upsert(record)

        let reader = HostStore(directory: directory)
        try await reader.load()
        let read = try #require(await reader.all().first)
        #expect(read.mac == "AB:CD:EF:12:34:56")
    }

    /// `record` writes a freshly resolved MAC, and a later reach with no ARP
    /// entry (nil) leaves the stored one in place rather than clearing it.
    @Test func recordStoresAMACAndDoesNotClearItOnANilReach() async throws {
        let directory = try directory()
        let store = HostStore(directory: directory)
        try await store.load()
        let seed = HostRecord(name: "GAMING-PC",
                              addresses: HostAddresses(local: "192.168.1.42"), port: 47989,
                              pairState: .paired)
        try await store.upsert(seed)

        let info = ServerInfo(state: "SUNSHINE_SERVER_FREE", appVersion: "7.1.431.0",
                              gfeVersion: nil, pairStatus: 1,
                              serverCodecModeSupport: 0, uniqueID: "uuid-w")
        _ = try await store.record(serverInfo: info, respondingAddress: "192.168.1.42",
                                   for: seed.id, mac: "AB:CD:EF:12:34:56")
        #expect(await store.all().first?.mac == "AB:CD:EF:12:34:56")

        // A reach over IPv6, or after the ARP entry aged out, carries no MAC.
        _ = try await store.record(serverInfo: info, respondingAddress: "192.168.1.42",
                                   for: seed.id, mac: nil)
        #expect(await store.all().first?.mac == "AB:CD:EF:12:34:56")
    }

    /// A record written before wake-on-LAN shipped has no `mac` key at all and
    /// has to decode to nil, not fail.
    @Test func aRecordWithoutAMACKeyDecodesToNil() throws {
        let json = """
        {"id":"\(UUID().uuidString)","name":"OLD-PC","addresses":{},"port":47989,
         "pairState":"paired","manuallyAdded":false,"prefersYUV444":false}
        """
        let record = try JSONDecoder().decode(HostRecord.self, from: Data(json.utf8))
        #expect(record.mac == nil)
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
        let url = URL.temporaryDirectory.appending(path: "serval-wol-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratch.append(url)
        return url
    }
}

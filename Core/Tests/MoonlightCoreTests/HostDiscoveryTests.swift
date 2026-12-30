import Darwin
import dnssd
import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

/// Discovery against the system's own Bonjour service.
///
/// Each test advertises made-up hosts under a service type of its own, on the
/// local-only interface, so nothing reaches the network and no running copy of
/// Serval sees them.
@Suite struct HostDiscoveryTests {
    private static let localOnly = UInt32.max
    private let type = "_svt\(UInt32.random(in: 0..<1_000_000_000))._tcp"

    /// The list used to appear 5 seconds late for a host with both families,
    /// and not at all beside one that had only IPv4 or was asleep. Nothing
    /// listens at any of these addresses.
    @Test func hostsAppearAtOnceAndIndependently() async throws {
        let both = FakeHost(type, "BOTH")
        both.set(["192.0.2.10", "2001:db8::10"])
        let v4Only = FakeHost(type, "V4-ONLY")
        v4Only.set(["192.0.2.11"])
        let noAddress = FakeHost(type, "NO-ADDRESS")

        let watcher = Watcher(type, Self.localOnly)
        // Quiet for long enough, so a missing family is really missing.
        #expect(await watcher.wait { hosts in
            hosts.map(\.name) == ["BOTH", "V4-ONLY"]
                && hosts[0].addresses == ["192.0.2.10", "2001:db8::10"]
                && hosts[1].addresses == ["192.0.2.11"]
                && hosts.allSatisfy(\.addressesAreComplete)
        })
        // Both were reported before that was known: nothing waits for it.
        #expect(watcher.history.contains { hosts in
            hosts.count == 2 && !hosts.contains(where: \.addressesAreComplete)
        })
        withExtendedLifetime((both, v4Only, noAddress)) {}
    }

    @Test func addressChangesArriveWhileBrowsing() async throws {
        let host = FakeHost(type, "GAMING-PC")
        host.set(["192.0.2.10", "2001:db8::10"])
        let watcher = Watcher(type, Self.localOnly)
        #expect(await watcher.wait { $0.first?.ipv6 == "2001:db8::10" })

        host.set(["192.0.2.10"])
        #expect(await watcher.wait {
            $0.first?.addresses == ["192.0.2.10"] && $0[0].addressesAreComplete
        }, "IPv6 was turned off")

        host.set(["192.0.2.77"])
        #expect(await watcher.wait { $0.first?.addresses == ["192.0.2.77"] }, "a new lease")
    }

    @Test func aHostThatShutsDownLeavesAndOneThatStartsArrives() async throws {
        let first = FakeHost(type, "FIRST")
        first.set(["192.0.2.10"])
        let watcher = Watcher(type, Self.localOnly)
        #expect(await watcher.wait { $0.map(\.name) == ["FIRST"] })

        let second = FakeHost(type, "SECOND")
        second.set(["192.0.2.11"])
        #expect(await watcher.wait { $0.map(\.name) == ["FIRST", "SECOND"] })

        first.stop()
        #expect(await watcher.wait { $0.map(\.name) == ["SECOND"] })
        withExtendedLifetime(second) {}
    }

    /// Anything can advertise a service. Caracal's port is fixed.
    @Test func aServiceOnAnotherPortIsNotAHost() async throws {
        let other = FakeHost(type, "OTHER", port: 47989)
        other.set(["192.0.2.10"])
        let host = FakeHost(type, "GAMING-PC")
        host.set(["192.0.2.11"])
        let watcher = Watcher(type, Self.localOnly)
        #expect(await watcher.wait { $0.map(\.name) == ["GAMING-PC"] })
        withExtendedLifetime(other) {}
    }

    /// A list held from before the window was hidden learns that nothing is
    /// left. Bonjour has no news to send about a network with nobody on it.
    @Test func anEmptyNetworkIsReported() async throws {
        let watcher = Watcher(type, Self.localOnly)
        #expect(await watcher.wait { $0.isEmpty })
    }

    /// The system's Bonjour service can restart under a running app. The list
    /// stays as it was, and news arrives again once the browse is reopened.
    @Test func aDroppedBrowseIsReopened() async throws {
        let first = FakeHost(type, "FIRST")
        first.set(["192.0.2.10"])
        let watcher = Watcher(type, Self.localOnly)
        #expect(await watcher.wait { $0.map(\.name) == ["FIRST"] })

        watcher.fail(with: DNSServiceErrorType(kDNSServiceErr_ServiceNotRunning))
        #expect(await watcher.wait(for: .interrupted) { $0.map(\.name) == ["FIRST"] })
        let second = FakeHost(type, "SECOND")
        second.set(["192.0.2.11"])
        #expect(await watcher.wait { $0.map(\.name) == ["FIRST", "SECOND"] })
        withExtendedLifetime((first, second)) {}
    }

    /// Without local network access the browse is refused, and an empty list
    /// says nothing. Allowing it is enough; nobody has to relaunch.
    @Test func aRefusedBrowseSaysSoAndIsTriedAgain() async throws {
        let host = FakeHost(type, "GAMING-PC")
        host.set(["192.0.2.10"])
        let watcher = Watcher(type, Self.localOnly)
        #expect(await watcher.wait { $0.count == 1 })

        watcher.fail(with: DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        #expect(await watcher.wait(for: .blocked) { $0.isEmpty })
        #expect(await watcher.wait { $0.map(\.name) == ["GAMING-PC"] })
        withExtendedLifetime(host) {}
    }

    /// The window hides and shows, and each time the list starts over.
    @Test func browsingCanStopAndStartAgain() async throws {
        let host = FakeHost(type, "GAMING-PC")
        host.set(["192.0.2.10"])
        let discovery = HostDiscovery(serviceType: type, interfaceIndex: Self.localOnly)
        for _ in 0..<3 {
            let stream = discovery.start()
            var names: [String] = []
            for await snapshot in stream {
                names = snapshot.hosts.map(\.name)
                break
            }
            #expect(names == ["GAMING-PC"], "the first snapshot already has it")
            discovery.stop()
        }
    }
}

/// Keeps what a browse reported and waits for a report that fits.
private final class Watcher: Sendable {
    private final class Log: Sendable {
        let snapshots = Mutex<[DiscoverySnapshot]>([])
    }

    private let log = Log()
    private let session: BonjourSession

    var history: [[DiscoveredHost]] { log.snapshots.withLock { $0.map(\.hosts) } }

    init(_ type: String, _ interface: UInt32) {
        session = BonjourSession(serviceType: type, interfaceIndex: interface) { [log] snapshot in
            log.snapshots.withLock { $0.append(snapshot) }
        }
        session.start()
    }

    deinit { session.cancel() }

    func fail(with error: DNSServiceErrorType) { session.fail(with: error) }

    /// Waits for the newest report to fit. The limit is only there to end a
    /// test that has failed; a busy Mac can take seconds over one that hasn't.
    func wait(for state: DiscoverySnapshot.State = .searching,
              until fits: ([DiscoveredHost]) -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            if let newest = log.snapshots.withLock({ $0.last }), newest.state == state,
               fits(newest.hosts) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// One advertised host whose addresses can change. Confined to `queue`.
private final class FakeHost: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fake-host")
    private let target: String
    private var service: DNSServiceRef?
    private var connection: DNSServiceRef?
    private var records: [String: DNSRecordRef] = [:]

    init(_ type: String, _ name: String, port: UInt16 = CaracalProtocol.apiPort) {
        target = "\(name)-\(UInt32.random(in: 0..<1_000_000)).local."
        queue.sync {
            DNSServiceCreateConnection(&connection)
            DNSServiceSetDispatchQueue(connection!, queue)
            DNSServiceRegister(&service, 0, .max, name, type, nil, target, port.bigEndian,
                               0, nil, nil, nil)
            DNSServiceSetDispatchQueue(service!, queue)
        }
    }

    deinit { stop() }

    func stop() {
        queue.sync {
            if let service { DNSServiceRefDeallocate(service) }
            if let connection { DNSServiceRefDeallocate(connection) }
            service = nil
            connection = nil
            records = [:]
        }
    }

    func set(_ addresses: [String]) {
        queue.sync {
            for (address, record) in records where !addresses.contains(address) {
                DNSServiceRemoveRecord(connection, record, 0)
                records[address] = nil
            }
            for address in addresses where records[address] == nil {
                let isV6 = address.contains(":")
                var bytes = [UInt8](repeating: 0, count: isV6 ? 16 : 4)
                inet_pton(isV6 ? AF_INET6 : AF_INET, address, &bytes)
                var record: DNSRecordRef?
                DNSServiceRegisterRecord(
                    connection, &record, DNSServiceFlags(kDNSServiceFlagsShared), .max, target,
                    UInt16(isV6 ? kDNSServiceType_AAAA : kDNSServiceType_A),
                    UInt16(kDNSServiceClass_IN), UInt16(bytes.count), bytes, 120,
                    { _, _, _, _, _ in }, nil)
                records[address] = record
            }
        }
    }
}

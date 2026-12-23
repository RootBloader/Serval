import Foundation
import Testing
@testable import MoonlightCore

/// What happens to a machine that advertises Sunshine and then refuses every
/// connection.
///
/// This is a state a LAN produces rather than an edge case: with client (AP)
/// isolation switched on, multicast still floods, so the mDNS advertisement
/// arrives intact while no unicast packet reaches the host. Measured against
/// GAME-PC on an isolated AP: `_nvstream._tcp` resolved to `GAME-PC.local:47989`
/// and every TCP connect to it, on both families, returned `EHOSTUNREACH`.
///
/// Discovery used to discard those, so the machine had no row at all and the
/// app looked like it could not see Sunshine. These cover the reporting path
/// that replaced the silence.
@Suite final class UnreachableDiscoveryTests {

    /// The whole point: it does not vanish.
    @Test func anUnreachableAdvertisementIsReportedRatherThanDropped() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()

        let result = try await store.merge(discovered: [
            DiscoveredHost(name: "GAME-PC", host: "", port: 0, reachable: false)
        ])

        #expect(result.unresolved.map(\.name) == ["GAME-PC"])
    }

    /// It must not become a row. A record with no address is something the user
    /// can select, try to pair, and fail at, and it sends `refresh` down its
    /// "no address on record" path, whose advice is to remove the host and add
    /// it again by address — wrong for a machine that is plainly on the network.
    @Test func anUnreachableAdvertisementNeverBecomesARecord() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()

        let result = try await store.merge(discovered: [
            DiscoveredHost(name: "GAME-PC", host: "", port: 0, reachable: false)
        ])

        #expect(result.records.isEmpty)
        #expect(result.discoverable.isEmpty)
        // And nothing was written for it, so it cannot outlive the condition.
        let stored = await store.all()
        #expect(stored.isEmpty)
    }

    /// A reachable advertisement still behaves exactly as it did.
    @Test func aReachableAdvertisementStillBecomesADiscoverableHost() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()

        let result = try await store.merge(discovered: [
            DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42", port: 47989)
        ])

        #expect(result.discoverable.map(\.name) == ["GAMING-PC"])
        #expect(result.unresolved.isEmpty)
    }

    /// A machine that answered on one pass and is blocked on the next has a row
    /// already. Reporting it in both places would describe one PC twice, once
    /// as itself and once as an anonymous blocked advertisement.
    @Test func aBlockedAdvertisementForAStoredHostDoesNotDuplicateIt() async throws {
        let directory = try directory()
        let store = HostStore(directory: directory)
        try await store.load()
        try await store.upsert(HostRecord(name: "GAME-PC", hostUUID: "uuid-1",
                                          addresses: HostAddresses(local: "192.168.1.42"),
                                          port: 47989, pairState: .paired,
                                          manuallyAdded: false))

        let result = try await store.merge(discovered: [
            DiscoveredHost(name: "GAME-PC", host: "", port: 0, reachable: false)
        ])

        #expect(result.records.map(\.name) == ["GAME-PC"])
        #expect(result.unresolved.isEmpty)
    }

    /// The two kinds arrive in one batch, because one machine being blocked
    /// says nothing about the others.
    @Test func reachableAndUnreachableAdvertisementsAreSortedApart() async throws {
        let store = HostStore(directory: try directory())
        try await store.load()

        let result = try await store.merge(discovered: [
            DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42", port: 47989),
            DiscoveredHost(name: "GAME-PC", host: "", port: 0, reachable: false)
        ])

        #expect(result.discoverable.map(\.name) == ["GAMING-PC"])
        #expect(result.unresolved.map(\.name) == ["GAME-PC"])
    }

    /// `reachable` defaults to true, so every existing call site keeps meaning
    /// what it meant. The flag is only ever set by the resolver's failure path.
    @Test func discoveredHostsAreReachableUnlessSaidOtherwise() {
        #expect(DiscoveredHost(name: "GAMING-PC", host: "192.168.1.42", port: 47989).reachable)
    }

    @Test func localNetworkAccessCheckHonorsTaskCancellation() async {
        let clock = ContinuousClock()
        let task = Task {
            await LocalNetworkAccess.check(address: "192.0.2.1", port: 9411,
                                           timeout: .seconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        let cancelledAt = clock.now
        task.cancel()
        let result = await task.value
        let elapsed = cancelledAt.duration(to: clock.now)
        #expect(result == .allowed)
        #expect(elapsed < .seconds(2))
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
        let url = URL.temporaryDirectory.appending(path: "serval-unreachable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratch.append(url)
        return url
    }
}

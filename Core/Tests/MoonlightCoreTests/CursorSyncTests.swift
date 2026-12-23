import Foundation
import Testing
@testable import MoonlightCore

@Suite struct CursorSyncPacketTests {
    @Test func packetRoundTripsWithTopLeftY() {
        let packet = CursorSyncPacket(kind: .edge,
                                      flags: CursorSyncFlags.cursorHidden,
                                      edge: .bottom,
                                      generation: 12,
                                      sequence: 44,
                                      x: 100,
                                      y: 65_000)
        #expect(CursorSyncPacket(encoded: packet.encoded()) == packet)
        #expect(packet.encoded().count == CursorSyncPacket.encodedLength)
    }

    @Test func malformedPacketsAreRejected() {
        #expect(CursorSyncPacket(encoded: Data(repeating: 0, count: 3)) == nil)
        var bytes = Data(repeating: 0, count: CursorSyncPacket.encodedLength)
        bytes[0] = 0xff
        #expect(CursorSyncPacket(encoded: bytes) == nil)
    }

}

@Suite @MainActor struct CursorSyncCoordinatorTests {
    @Test func acquireWaitsForHostAcknowledgement() {
        let coordinator = CursorSyncCoordinator()
        var sent: [CursorSyncPacket] = []
        coordinator.onSend = { sent.append($0) }

        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.25, y: 0.75))
        #expect(coordinator.ownership == .placingWindows(generation: 1))
        #expect(sent.count == 1)
        #expect(sent[0].kind == .acquire)
        #expect(sent[0].x == 16_384)
        #expect(sent[0].y == 49_151)

        coordinator.acknowledgeWindows(generation: 1)
        #expect(coordinator.ownership == .windows(generation: 1))
    }

    @Test func acknowledgementCarriesTheFirstCurrentHostState() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))

        #expect(coordinator.acknowledgeWindows(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 16_384,
            y: 49_151)))

        #expect(coordinator.latestHostPositionIsCurrent)
        #expect(coordinator.latestHostFlags == 0)
        #expect(coordinator.usesNormalizedDesktopMotion)
        #expect(coordinator.clientCursorPosition == CGPoint(
            x: CGFloat(16_384) / 65_535,
            y: CGFloat(49_151) / 65_535))
    }

    @Test(arguments: [
        CursorSyncFlags.cursorHidden,
        CursorSyncFlags.cursorClipped,
        CursorSyncFlags.foregroundFullscreen,
        CursorSyncFlags.handoffSuppressed
    ])
    func gameAndRestrictedCursorStatesKeepOrdinaryRelativeMotion(flags: UInt8) {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))

        #expect(coordinator.acknowledgeWindows(CursorSyncPacket(
            kind: .acquireAck,
            flags: flags,
            generation: 1,
            x: 32_768,
            y: 32_768)))

        #expect(!coordinator.usesNormalizedDesktopMotion)
        #expect(coordinator.clientCursorPosition == nil)
    }

    @Test func normalizedDesktopCursorUsesTheCurrentViewportAndExposesCrossing() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(coordinator.acknowledgeWindows(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768)))
        coordinator.seedClientCursor(atTopLeft: CGPoint(x: 0.5, y: 0.5))

        #expect(coordinator.advanceNormalizedDesktopMotion(
            deltaX: 200,
            deltaY: -150,
            viewportWidth: 800,
            viewportHeight: 600) == CursorSyncDesktopMotion(
                proposedPosition: CGPoint(x: 0.75, y: 0.25),
                position: CGPoint(x: 0.75, y: 0.25)))
        #expect(coordinator.advanceNormalizedDesktopMotion(
            deltaX: 300,
            deltaY: 0,
            viewportWidth: 800,
            viewportHeight: 600) == CursorSyncDesktopMotion(
                proposedPosition: CGPoint(x: 1.125, y: 0.25),
                position: CGPoint(x: 1, y: 0.25)))
    }

    @Test func returningFromGameReseedsFromTheNewestHostPosition() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(coordinator.acknowledgeWindows(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 10_000,
            y: 20_000)))
        #expect(coordinator.clientCursorPosition == nil)

        #expect(coordinator.receiveHostPosition(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 50_000,
            y: 40_000)))

        #expect(coordinator.usesNormalizedDesktopMotion)
        #expect(coordinator.clientCursorPosition == CGPoint(
            x: CGFloat(50_000) / 65_535,
            y: CGFloat(40_000) / 65_535))
    }

    @Test func staleAcknowledgementDoesNotAcquireWindows() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))

        #expect(!coordinator.acknowledgeWindows(generation: 99))
        #expect(coordinator.ownership == .placingWindows(generation: 1))
    }

    @Test func hostCanDeclinePendingAcquire() {
        let coordinator = CursorSyncCoordinator()
        var sent: [CursorSyncPacket] = []
        coordinator.onSend = { sent.append($0) }
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))

        #expect(coordinator.declineWindows(generation: 1))
        #expect(coordinator.ownership == .macOS)
        #expect(sent.map(\.kind) == [.acquire])
        #expect(!coordinator.declineWindows(generation: 1))
    }

    @Test func staleHostReportsDoNotAdvanceState() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        coordinator.acknowledgeWindows(generation: 1)
        coordinator.receiveHostPosition(CursorSyncPacket(kind: .position,
                                                          generation: 1,
                                                          sequence: 4))
        coordinator.receiveHostPosition(CursorSyncPacket(kind: .position,
                                                          generation: 1,
                                                          sequence: 3))
        #expect(coordinator.reportsReceived == 1)
        #expect(coordinator.latestHostPosition == CGPoint(x: 0, y: 0))
    }

    @Test func latestHostPositionSurvivesReleaseButNotReset() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        coordinator.acknowledgeWindows(generation: 1)
        coordinator.receiveHostPosition(CursorSyncPacket(kind: .position,
                                                          generation: 1,
                                                          sequence: 8,
                                                          x: 49_151,
                                                          y: 16_384))
        #expect(coordinator.latestHostPositionIsCurrent)

        coordinator.releaseWindows()
        #expect(!coordinator.latestHostPositionIsCurrent)
        #expect(coordinator.latestHostPosition == CGPoint(
            x: CGFloat(49_151) / 65_535,
            y: CGFloat(16_384) / 65_535))

        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.25, y: 0.75))
        #expect(!coordinator.latestHostPositionIsCurrent)

        coordinator.reset()
        #expect(coordinator.latestHostPosition == nil)
        #expect(!coordinator.latestHostPositionIsCurrent)
    }

    /// A release does not reach the host instantly, so reports stamped with
    /// the generation it closes stay in flight behind it. Accepting those as
    /// current kept a client that owned nothing treating the host's cursor as
    /// live; the retained position still updates, since that is what a
    /// keyboard restore reads.
    @Test func reportsFromAClosedGenerationAreNoLongerCurrent() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        coordinator.acknowledgeWindows(generation: 1)
        coordinator.receiveHostPosition(CursorSyncPacket(kind: .position,
                                                          generation: 1,
                                                          sequence: 1,
                                                          x: 40_000,
                                                          y: 20_000))
        #expect(coordinator.latestHostPositionIsCurrent)

        coordinator.releaseWindows()
        #expect(!coordinator.receiveHostPosition(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 2,
            x: 0,
            y: 0)))
        #expect(!coordinator.latestHostPositionIsCurrent)
        #expect(coordinator.latestHostPosition == CGPoint(
            x: CGFloat(40_000) / 65_535,
            y: CGFloat(20_000) / 65_535))

        // Telemetry the host sends while nobody owns its cursor is stamped
        // zero, and that still moves the point a keyboard restore would use.
        #expect(coordinator.receiveHostPosition(CursorSyncPacket(
            kind: .position,
            generation: 0,
            sequence: 3,
            x: 10_000,
            y: 10_000)))
        #expect(!coordinator.latestHostPositionIsCurrent)
        #expect(coordinator.latestHostPosition == CGPoint(
            x: CGFloat(10_000) / 65_535,
            y: CGFloat(10_000) / 65_535))
    }

    /// An acquire the host never answered is still an acquire the host may
    /// have applied: it answers only after reading its own cursor, so it can
    /// take ownership and leave the client waiting. Giving up on one has to
    /// close it on the wire, and must not cost the position the next
    /// acquisition will be placed from.
    @Test func abandoningAnUnacknowledgedAcquireReleasesItAndKeepsThePosition() {
        let coordinator = CursorSyncCoordinator()
        var sent: [CursorSyncPacket] = []
        coordinator.onSend = { sent.append($0) }
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        coordinator.acknowledgeWindows(generation: 1)
        coordinator.receiveHostPosition(CursorSyncPacket(kind: .position,
                                                          generation: 1,
                                                          sequence: 1,
                                                          x: 40_000,
                                                          y: 20_000))
        coordinator.releaseWindows()
        sent.removeAll()

        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.25, y: 0.25))
        #expect(coordinator.ownership == .placingWindows(generation: 2))
        coordinator.releaseWindows()

        #expect(sent.map(\.kind) == [.acquire, .release])
        #expect(sent.last?.generation == 2)
        #expect(coordinator.ownership == .macOS)
        #expect(coordinator.latestHostPosition == CGPoint(
            x: CGFloat(40_000) / 65_535,
            y: CGFloat(20_000) / 65_535))
    }

    /// The router's published policy rides on this callback, so an acquire that
    /// is abandoned before the host answers has to fire it like any other move.
    @Test func abandoningAnAcquireAnnouncesTheOwnershipChange() {
        let coordinator = CursorSyncCoordinator()
        var announced = 0
        coordinator.onOwnershipChange = { announced += 1 }

        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(announced == 1)

        coordinator.releaseWindows()
        #expect(coordinator.ownership == .macOS)
        #expect(announced == 2)
        #expect(coordinator.transitions == 2)

        // Releasing when nothing is owned is not a move.
        coordinator.releaseWindows()
        #expect(announced == 2)
    }

    @Test func reliableEdgeBecomesTheLatestHostPosition() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        coordinator.acknowledgeWindows(generation: 1)

        #expect(coordinator.receiveHostEdge(CursorSyncPacket(
            kind: .edge,
            edge: .right,
            generation: 1,
            x: 65_535,
            y: 32_768)))
        #expect(coordinator.latestHostPosition == CGPoint(
            x: 1,
            y: CGFloat(32_768) / 65_535))
    }

    @Test func gameSuppressionKeepsWindowsOwnership() {
        let coordinator = CursorSyncCoordinator()
        coordinator.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        coordinator.acknowledgeWindows(generation: 1)

        coordinator.receiveHostPosition(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.handoffSuppressed,
            generation: 1,
            sequence: 1
        ))
        #expect(coordinator.handoffSuppressed)
        #expect(coordinator.ownership == .windows(generation: 1))

        coordinator.receiveHostPosition(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 2
        ))
        #expect(!coordinator.handoffSuppressed)
        #expect(coordinator.ownership == .windows(generation: 1))
    }
}

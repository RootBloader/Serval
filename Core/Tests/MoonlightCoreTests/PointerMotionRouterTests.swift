import Testing
@testable import MoonlightCore

@Suite struct PointerMotionRouterTests {
    private typealias Policy = PointerMotionRouter.PolicySnapshot

    private func makeRouter(
        _ policy: Policy
    ) -> (PointerMotionRouter, RecordingPointerEventSink) {
        let sink = RecordingPointerEventSink()
        return (PointerMotionRouter(sink: sink, policy: policy), sink)
    }

    @Test func publishedPolicyReadsBackIntact() {
        let (router, _) = makeRouter(Policy())
        // 2.5 is a multiple of the word's quantum, so it survives the packing
        // exactly. The generation is above 2^31 to catch a sign slip in the
        // 32-bit field.
        let published = Policy(transport: .normalized,
                               deltaSource: .gameController,
                               sensitivity: 2.5,
                               hostEdges: [.left, .bottom],
                               generation: 4_000_000_017)
        router.publish(published)

        #expect(router.policy == published)
        #expect(router.policy.transport == .normalized)
        #expect(router.policy.deltaSource == .gameController)
        #expect(router.policy.sensitivity == 2.5)
        #expect(router.policy.hostEdges == [.left, .bottom])
        #expect(router.policy.generation == 4_000_000_017)
    }

    @Test func anUnpublishedRouterIsSuspended() {
        let (router, sink) = makeRouter(Policy())
        #expect(router.policy.transport == .suspended)
        #expect(router.submit(deltaX: 5, deltaY: 5, from: .appKit) == .deferToMainActor)
        #expect(sink.events.isEmpty)
    }

    @Test func sensitivityRoundsToTheWordsQuantum() {
        let (router, _) = makeRouter(Policy())
        router.publish(Policy(sensitivity: 0.1))
        #expect(abs(router.policy.sensitivity - 0.1) <= Policy.sensitivityQuantum)

        // Values PointerInputConfiguration would never produce still have to
        // leave a usable pointer behind rather than a dead one.
        router.publish(Policy(sensitivity: .nan))
        #expect(router.policy.sensitivity == 1)
        router.publish(Policy(sensitivity: -3))
        #expect(router.policy.sensitivity == 1)
    }

    @Test func deltasFromAnotherTransportAreIgnored() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary, deltaSource: .appKit, sensitivity: 1))

        #expect(router.submit(deltaX: 9, deltaY: 9, from: .gameController) == .ignored)
        #expect(sink.events.isEmpty)
        #expect(router.submissionsIgnored == 1)
        #expect(router.submissionsSent == 0)
    }

    @Test(arguments: [PointerMotionRouter.Transport.normalized, .absolute, .suspended])
    func aTransportTheRouterDoesNotOwnDefers(transport: PointerMotionRouter.Transport) {
        let (router, sink) = makeRouter(
            Policy(transport: transport, deltaSource: .appKit, sensitivity: 1))

        #expect(router.submit(deltaX: 4, deltaY: -4, from: .appKit) == .deferToMainActor)
        #expect(sink.events.isEmpty)
        #expect(router.submissionsDeferred == 1)
    }

    @Test func ordinaryMotionAppliesSensitivityAndSends() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary, deltaSource: .appKit, sensitivity: 2))

        #expect(router.submit(deltaX: 3, deltaY: -4, from: .appKit) == .sent)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 6, y: -8))])
        #expect(router.submissionsSent == 1)
        #expect(router.takePendingEdgeCrossing() == nil)
    }

    @Test func subPixelMotionIsHeldUntilItIsWorthAPacket() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary, deltaSource: .appKit, sensitivity: 1))

        for _ in 0..<3 {
            #expect(router.submit(deltaX: 0.25, deltaY: 0, from: .appKit) == .sent)
        }
        #expect(sink.events.isEmpty)

        #expect(router.submit(deltaX: 0.25, deltaY: 0, from: .appKit) == .sent)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 1, y: 0))])
        // Every one of the four was accepted, including the three that had no
        // whole unit to send yet.
        #expect(router.submissionsSent == 4)
    }

    @Test func outwardMotionAtAPinnedEdgeCrossesInsteadOfSending() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 2,
                   hostEdges: [.left],
                   generation: 7))

        #expect(router.submit(deltaX: -5, deltaY: 0, from: .appKit) == .crossedEdge)
        #expect(sink.events.isEmpty)
        #expect(router.edgeCrossings == 1)
        #expect(router.submissionsSent == 0)

        let crossing = router.takePendingEdgeCrossing()
        #expect(crossing?.edge == .left)
        #expect(crossing?.generation == 7)
        // Raw Mac points, not the sensitivity-scaled 10.
        #expect(crossing?.outwardDistance == 5)
    }

    /// A cursor sliding down a pinned left edge while leaning into it. The
    /// slide goes out at once, so it doesn't stop for as long as the main
    /// actor takes to answer the crossing.
    @Test func motionAlongAPinnedEdgeIsSentWhileTheOutwardPartWaits() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .gameController,
                   sensitivity: 2,
                   hostEdges: [.left],
                   generation: 7))

        #expect(router.submit(deltaX: -5, deltaY: 3, from: .gameController) == .crossedEdge)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 0, y: 6))])
        #expect(router.takePendingEdgeCrossing()?.edge == .left)

        // More of the same before the main actor gets to it.
        #expect(router.submit(deltaX: -2, deltaY: 1, from: .gameController) == .crossedEdge)
        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: 0, y: 6)),
            .relativeMotion(RelativePointerDelta(x: 0, y: 2))
        ])

        // The handoff is refused: nothing is beside that edge. The push
        // against it is ordinary motion after all, both samples' worth.
        #expect(router.sendWithheldMotion())
        #expect(sink.events.last == .relativeMotion(RelativePointerDelta(x: -14, y: 0)))
        // Sent once.
        #expect(!router.sendWithheldMotion())
        #expect(sink.events.count == 3)
    }

    @Test func aCompletedHandoffDropsTheOutwardMotionItHeldBack() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: [.left]))

        #expect(router.submit(deltaX: -9, deltaY: 0, from: .appKit) == .crossedEdge)
        router.discardWithheldMotion()
        #expect(!router.sendWithheldMotion())
        #expect(sink.events.isEmpty)
    }

    /// Out of a corner both axes push at a clamped boundary, so both wait.
    /// Only the axis that points back into the desktop is sent.
    @Test func aCornerHoldsBackEveryOutwardAxis() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: [.right, .bottom]))

        #expect(router.submit(deltaX: 4, deltaY: 6, from: .appKit) == .crossedEdge)
        #expect(sink.events.isEmpty)
        #expect(router.submit(deltaX: -3, deltaY: 6, from: .appKit) == .crossedEdge)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: -3, y: 0))])

        #expect(router.sendWithheldMotion())
        #expect(sink.events.last == .relativeMotion(RelativePointerDelta(x: 4, y: 12)))
    }

    /// Held back as ordinary relative motion. A transport that has moved on
    /// can't take it, & it doesn't wait for the next one that can.
    @Test func withheldMotionIsDroppedWhenTheTransportHasChanged() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: [.top]))

        #expect(router.submit(deltaX: 0, deltaY: -8, from: .appKit) == .crossedEdge)
        router.publish(Policy(transport: .normalized, deltaSource: .appKit, sensitivity: 1))
        #expect(!router.sendWithheldMotion())
        router.publish(Policy(transport: .ordinary, deltaSource: .appKit, sensitivity: 1))
        #expect(!router.sendWithheldMotion())
        #expect(sink.events.isEmpty)
    }

    /// A sample the old source still owes the host passes the source gate,
    /// & nothing else: it's routed under the policy in force.
    @Test func aCarriedSampleIsSentWhateverTheAuthoritativeSource() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary, deltaSource: .gameController, sensitivity: 2))

        #expect(router.submit(deltaX: 3, deltaY: 0, from: .appKit) == .ignored)
        #expect(router.submitCarried(deltaX: 3, deltaY: -1) == .sent)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 6, y: -2))])
        #expect(router.submissionsSent == 1)

        router.publish(Policy(transport: .normalized, deltaSource: .appKit, sensitivity: 2))
        #expect(router.submitCarried(deltaX: 3, deltaY: -1) == .deferToMainActor)
        #expect(sink.events.count == 1)
    }

    @Test func inwardMotionFromAPinnedEdgeSendsNormally() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: [.left]))

        #expect(router.submit(deltaX: 5, deltaY: 0, from: .appKit) == .sent)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 5, y: 0))])
        #expect(router.takePendingEdgeCrossing() == nil)
        #expect(router.edgeCrossings == 0)
    }

    /// The sign that matters: `deltaY` is positive downward, so the top edge is
    /// crossed by a negative delta and the bottom by a positive one.
    @Test(arguments: [
        (PointerMotionRouter.HostEdges.top, -3.0, true),
        (PointerMotionRouter.HostEdges.top, 3.0, false),
        (PointerMotionRouter.HostEdges.bottom, 3.0, true),
        (PointerMotionRouter.HostEdges.bottom, -3.0, false)
    ])
    func verticalEdgesUseDownwardPositiveDeltaY(
        edges: PointerMotionRouter.HostEdges, deltaY: Double, crosses: Bool
    ) {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: edges))

        let outcome = router.submit(deltaX: 0, deltaY: deltaY, from: .appKit)
        if crosses {
            #expect(outcome == .crossedEdge)
            #expect(sink.events.isEmpty)
            #expect(router.takePendingEdgeCrossing()?.edge
                == (edges == .top ? .top : .bottom))
        } else {
            #expect(outcome == .sent)
            #expect(sink.events.count == 1)
            #expect(router.takePendingEdgeCrossing() == nil)
        }
    }

    @Test func aCornerLeavesThroughTheEdgeTheSampleFavours() {
        let (router, _) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: [.right, .bottom]))

        #expect(router.submit(deltaX: 2, deltaY: 9, from: .appKit) == .crossedEdge)
        #expect(router.takePendingEdgeCrossing()?.edge == .bottom)

        #expect(router.submit(deltaX: 9, deltaY: 2, from: .appKit) == .crossedEdge)
        #expect(router.takePendingEdgeCrossing()?.edge == .right)
    }

    @Test func theCrossingSlotDrainsOnlyOnce() {
        let (router, _) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: [.right],
                   generation: 3))

        #expect(router.submit(deltaX: 1.5, deltaY: 0, from: .appKit) == .crossedEdge)
        #expect(router.takePendingEdgeCrossing()
            == PointerMotionRouter.PendingEdgeCrossing(
                edge: .right, generation: 3, outwardDistance: 1.5))
        #expect(router.takePendingEdgeCrossing() == nil)
    }

    @Test func countersFollowTheOutcomes() {
        let (router, sink) = makeRouter(
            Policy(transport: .ordinary,
                   deltaSource: .appKit,
                   sensitivity: 1,
                   hostEdges: [.left]))

        #expect(router.submit(deltaX: 1, deltaY: 0, from: .appKit) == .sent)
        #expect(router.submit(deltaX: 1, deltaY: 0, from: .gameController) == .ignored)
        #expect(router.submit(deltaX: -1, deltaY: 0, from: .appKit) == .crossedEdge)
        router.publish(Policy(transport: .absolute, deltaSource: .appKit, sensitivity: 1))
        #expect(router.submit(deltaX: 1, deltaY: 0, from: .appKit) == .deferToMainActor)

        #expect(router.submissionsSent == 1)
        #expect(router.submissionsIgnored == 1)
        #expect(router.edgeCrossings == 1)
        #expect(router.submissionsDeferred == 1)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 1, y: 0))])
    }
}

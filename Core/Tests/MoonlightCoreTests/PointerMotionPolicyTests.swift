import AppKit
import CMoonlight
import Testing
@testable import MoonlightCore

/// What ``StreamInputController`` publishes to ``PointerMotionRouter``, driven
/// through the transitions that change it.
///
/// The sample path reads this snapshot and nothing else, so a transition that
/// forgets to republish leaves the router acting on a policy that stopped being
/// true. These tests are the check on that: each one moves one thing and reads
/// the published word back, rather than reading the main actor's own state,
/// which would agree with itself no matter what.
@MainActor
@Suite struct PointerMotionPolicyTests {
    private typealias Transport = PointerMotionRouter.Transport
    private typealias HostEdges = PointerMotionRouter.HostEdges

    /// A capture with the host cursor pinned against the left edge of its
    /// desktop and reporting a hidden cursor, which is the ordinary relative
    /// game transport rather than the normalized desktop one.
    private func capturedAtLeftEdge(
        _ controller: StreamInputController
    ) {
        // Off-screen, so `startCapture()` takes the non-local path and acquires
        // from the video centre rather than from wherever the real pointer is.
        controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        controller.cursorSyncPacketSender = { _ in }
        controller.startCapture()
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 0,
            y: 32_768))
    }

    @Test func aControllerWithNoCaptureIsSuspended() {
        let controller = makeController()
        #expect(controller.motionRouter.policy.transport == .suspended)
        #expect(controller.motionRouter.policy.hostEdges == [])
        #expect(controller.motionRouter.policy.generation == 0)
        #expect(controller.motionRouter.policy.deltaSource == .appKit)
    }

    @Test func anAcquireInFlightSuspendsUntilTheHostAnswers() {
        let controller = makeController()
        defer { controller.endGuarding() }
        controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        controller.cursorSyncPacketSender = { _ in }
        controller.startCapture()

        // Ownership has moved and the generation is open, but nothing may be
        // sent through the router until the host acknowledges it.
        #expect(!controller.isCapturing)
        #expect(controller.motionRouter.policy.transport == .suspended)
        #expect(controller.motionRouter.policy.generation == 1)

        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 32_768,
            y: 32_768))
        #expect(controller.isCapturing)
        #expect(controller.motionRouter.policy.transport == .ordinary)
        #expect(controller.motionRouter.policy.generation == 1)
    }

    @Test func aHostReportAtADesktopEdgePublishesThatEdge() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)

        #expect(controller.motionRouter.policy.hostEdges == [.left])

        // Moving off the edge takes it away again on the next report.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 32_768,
            y: 32_768))
        #expect(controller.motionRouter.policy.hostEdges == [])

        // A corner is two edges at once, and the fast path is what decides
        // which of them a diagonal sample leaves through.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 2,
            x: 65_535,
            y: 65_535))
        #expect(controller.motionRouter.policy.hostEdges == [.right, .bottom])
    }

    @Test func aMouseButtonEmptiesThePublishedEdgesAndPuttingItBackRestoresThem() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        #expect(controller.motionRouter.policy.hostEdges == [.left])

        _ = controller.handleLocalEvent(
            mouseButtonEvent(.leftMouseDown, buttonNumber: 0))
        // The client refuses a local handoff while a button is held, so the
        // edge has to leave the snapshot with the press rather than with the
        // next 60 Hz host report.
        #expect(controller.motionRouter.policy.hostEdges == [])

        _ = controller.handleLocalEvent(
            mouseButtonEvent(.leftMouseUp, buttonNumber: 0))
        #expect(controller.motionRouter.policy.hostEdges == [.left])
    }

    @Test func flippingThePointerModeMovesTheTransportAndDropsTheEdges() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        #expect(controller.motionRouter.policy.transport == .ordinary)

        controller.togglePointerModeOverride()
        #expect(controller.motionRouter.policy.transport == .absolute)
        // Absolute mode's handoff is `releaseAtLocalAbsoluteEdge`, which works
        // off the associated Mac cursor rather than the host's report, so the
        // tracked-edge set has nothing to say in it.
        #expect(controller.motionRouter.policy.hostEdges == [])

        controller.togglePointerModeOverride()
        #expect(controller.motionRouter.policy.transport == .ordinary)
        #expect(controller.motionRouter.policy.hostEdges == [.left])
    }

    @Test func aVisibleDesktopCursorPublishesTheNormalizedTransport() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        #expect(controller.motionRouter.policy.transport == .ordinary)

        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)
        // The edge set does not depend on which transport is carrying motion.
        #expect(controller.motionRouter.policy.hostEdges == [.left])

        // Back into a game, and the ordinary relative packet with it.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 2,
            x: 0,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .ordinary)
    }

    @Test func handoffSuppressionEmptiesTheEdges() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        #expect(controller.motionRouter.policy.hostEdges == [.left])

        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden | CursorSyncFlags.handoffSuppressed,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 32_768))
        #expect(controller.motionRouter.policy.hostEdges == [])
    }

    /// Windows' modal window-move loop clips the cursor, so pressing a title bar
    /// reports `cursorClipped` for a sample or two. Acting on that mid-drag tore
    /// the transport down and rebuilt it, which warped the local cursor, armed a
    /// rebase, and handed Windows an absolute position: dragging a window was the
    /// one drag that did not work, and only in Default pointer mode.
    @Test func aClippedSampleDuringADragDoesNotMoveTheTransport() {
        let controller = makeController()
        defer { controller.endGuarding() }
        var buttons = 0
        controller.pressedMouseButtonsOverride = { buttons }
        capturedAtLeftEdge(controller)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 16_384,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)

        buttons = 1
        _ = controller.handleLocalEvent(
            mouseButtonEvent(.leftMouseDown, buttonNumber: 0))

        // The clip arrives, and is ignored for as long as the button is down.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorClipped | CursorSyncFlags.handoffSuppressed,
            generation: 1,
            sequence: 2,
            x: 16_384,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)

        // So is the clip going away again, which is what used to send the
        // absolute position that ended the drag.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 3,
            x: 16_384,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)
    }

    /// The other half: a transport change the drag held back is not lost, it is
    /// applied once the gesture ends, against the transport that stayed
    /// installed for the whole of it rather than the state one packet ago.
    @Test func aTransportChangeHeldBackByADragLandsOnTheRelease() {
        let controller = makeController()
        defer { controller.endGuarding() }
        var buttons = 0
        controller.pressedMouseButtonsOverride = { buttons }
        capturedAtLeftEdge(controller)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 16_384,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)

        buttons = 1
        _ = controller.handleLocalEvent(
            mouseButtonEvent(.leftMouseDown, buttonNumber: 0))
        // A game takes the cursor during the drag. Held back, like the clip.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 2,
            x: 16_384,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)

        buttons = 0
        _ = controller.handleLocalEvent(
            mouseButtonEvent(.leftMouseUp, buttonNumber: 0))
        #expect(controller.motionRouter.policy.transport == .ordinary)
    }

    @Test func turningCursorSyncOffEmptiesTheEdges() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        #expect(controller.motionRouter.policy.hostEdges == [.left])

        controller.setCursorSyncEnabled(false)
        #expect(controller.motionRouter.policy.hostEdges == [])
    }

    @Test func releasingSuspendsAndClosesTheGeneration() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        #expect(controller.motionRouter.policy.generation == 1)

        controller.stopCapture()
        #expect(controller.motionRouter.policy.transport == .suspended)
        #expect(controller.motionRouter.policy.hostEdges == [])
        #expect(controller.motionRouter.policy.generation == 0)
    }

    @Test func aHostEdgePacketSuspendsTheSamplePath() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)

        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .edge,
            edge: .left,
            generation: 1,
            x: 0,
            y: 32_768))
        #expect(!controller.isCapturing)
        #expect(controller.motionRouter.policy.transport == .suspended)
        #expect(controller.motionRouter.policy.generation == 0)
    }

    @Test func hoverCaptureAndItsPromotionBothPublish() {
        var streamWindowIsKey = false
        let controller = makeController(streamWindowIsKey: { streamWindowIsKey })
        defer { controller.endGuarding() }
        controller.onHoverCaptureRequest = { controller.startCaptureFromHover() }
        controller.onBackgroundCapturePromotionRequest = {
            streamWindowIsKey = true
        }

        controller.updatePointerHover(inside: true, streamIsFrontmost: true)
        #expect(controller.isCapturing)
        // No Cursor Sync sender in this fixture, so the hover engages straight
        // into ordinary relative capture with no generation open.
        #expect(controller.motionRouter.policy.transport == .ordinary)

        _ = controller.handleLocalEvent(
            mouseButtonEvent(.leftMouseDown, buttonNumber: 0))
        #expect(controller.motionRouter.policy.transport == .ordinary)

        _ = controller.handleLocalEvent(
            mouseButtonEvent(.leftMouseUp, buttonNumber: 0))
        controller.stopCapture()
        #expect(controller.motionRouter.policy.transport == .suspended)
    }

    @Test func sensitivityReachesTheSnapshot() {
        let controller = makeController()
        controller.pointerConfiguration = PointerInputConfiguration(
            sensitivity: 2.5, pointerMode: .relative)
        #expect(controller.motionRouter.policy.sensitivity == 2.5)
    }

    // MARK: - The ordinary send and the edge decision

    @Test func ordinaryRelativeMotionIsSentOnceThroughTheRouter() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        // Off the edge, so nothing about this sample is a handoff.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 32_768,
            y: 32_768))

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 7, deltaY: -3)) == nil)

        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: 7, y: -3))
        ])
        #expect(controller.motionRouter.submissionsSent == 1)
        #expect(cursor.releasePoints.isEmpty)
    }

    @Test func oneLargeOutwardMovementCrossesInOneGo() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)

        // One sample, far past the edge. No waiting for the next 60 Hz host
        // report, and no clamped packet reaching Windows on the way out.
        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 0)) == nil)

        #expect(!controller.isCapturing)
        // Two points outside the left seam, at the host cursor's own height:
        // the same point `releaseAtTrackedRelativeEdge` would have computed.
        let viewport = CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        #expect(cursor.releasePoints == [CGPoint(
            x: viewport.minX - 2,
            y: viewport.maxY - viewport.height * CGFloat(32_768) / 65_535)])
        #expect(sink.events.isEmpty)
        #expect(controller.motionRouter.edgeCrossings == 1)
    }

    @Test func aRefusedHandoffGateResumesMotionInsteadOfWedging() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        // The display-alignment gate the app installs while its own fullscreen
        // mode is running, saying this edge has nothing next to it.
        controller.cursorEdgeHandoffAllowed = { _, _ in false }

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 0)) == nil)

        // Capture is kept and the sample still travels, rather than being
        // swallowed by a crossing nobody will complete.
        #expect(controller.isCapturing)
        #expect(cursor.releasePoints.isEmpty)
        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: -400, y: 0))
        ])
        // And the fast path stops asking, so the next sample is ordinary
        // motion rather than another crossing the gate would refuse.
        #expect(controller.motionRouter.policy.hostEdges == [])

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -5, deltaY: 0)) == nil)
        #expect(sink.events.count == 2)
        #expect(controller.motionRouter.edgeCrossings == 1)

        // The gate's answer is about one seam point, & the seam point comes
        // from the host position. A report that repeats the position repeats
        // the question, so the refusal stands. Cleared by every report, the
        // sample path would raise the same crossing again 60 times a second.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 32_768))
        #expect(controller.motionRouter.policy.hostEdges == [])
        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -5, deltaY: 0)) == nil)
        #expect(sink.events.count == 3)
        #expect(controller.motionRouter.edgeCrossings == 1)

        // The cursor slid along the edge: a new seam point, & the gate is
        // asked again.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 2,
            x: 0,
            y: 40_000))
        #expect(controller.motionRouter.policy.hostEdges == [.left])
    }

    /// The GameController path at a pinned edge whose handoff is refused: a
    /// fullscreen stream with no display beside it, & a game cursor resting
    /// against the left of the desktop while the hand slides down & leans
    /// left. The slide goes out with each delta, & the lean once the main
    /// thread has refused the crossing.
    @Test func gameControllerMotionAtARefusedEdgeLosesNothing() {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        controller.gameControllerActivityOverride = {
            GCMouseActivity(deltas: 500, lastDeltaAt: .greatestFiniteMagnitude,
                            runStartedAt: 1)
        }
        capturedAtLeftEdge(controller)
        controller.cursorEdgeHandoffAllowed = { _, _ in false }
        #expect(controller.motionRouter.policy.deltaSource == .gameController)
        #expect(controller.motionRouter.policy.hostEdges == [.left])

        // Two deltas arrive on GameController's queue before the main thread
        // has seen the movement. The slide goes out at once.
        for _ in 0..<2 {
            #expect(controller.motionRouter.submit(
                deltaX: -5, deltaY: 3, from: .gameController) == .crossedEdge)
        }
        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: 0, y: 3)),
            .relativeMotion(RelativePointerDelta(x: 0, y: 3))
        ])

        // AppKit's copy is the wake-up. The gate refuses, so the lean is
        // motion too, & it goes out once: GameController's, not this copy.
        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -30, deltaY: 18, counts: (-10, 6))) == nil)
        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: 0, y: 3)),
            .relativeMotion(RelativePointerDelta(x: 0, y: 3)),
            .relativeMotion(RelativePointerDelta(x: -10, y: 0))
        ])
        #expect(controller.isCapturing)

        // From here the edge is ordinary, through a host report that repeats
        // the position.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 32_768))
        #expect(controller.motionRouter.submit(
            deltaX: -5, deltaY: 3, from: .gameController) == .sent)
        #expect(sink.events.last == .relativeMotion(RelativePointerDelta(x: -5, y: 3)))
        #expect(controller.motionRouter.edgeCrossings == 2)
    }

    /// A handoff that goes through drops what was held back for it: that
    /// motion is what carried the pointer out.
    @Test func aCompletedHandoffSendsNoOutwardMotion() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 7)) == nil)
        #expect(!controller.isCapturing)
        // The slide along the edge was motion. The push through it wasn't.
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 0, y: 7))])
        #expect(!controller.motionRouter.sendWithheldMotion())
    }

    /// Both edge paths funnel into one `release(cursorAt:)`, and the design
    /// leans on the first one through winning. This is that claim tested rather
    /// than assumed: a second release returns at its `isCapturing` guard,
    /// before the cursor is placed, so it can neither warp the pointer twice
    /// nor send a second Cursor Sync release for a generation already closed.
    @Test func asecondReleaseAfterARouterCrossingIsHarmless() {
        let cursor = ReleaseRecorder()
        var releasePackets = 0
        let controller = makeController(cursor: cursor)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        controller.cursorSyncPacketSender = { packet in
            if packet.kind == .release { releasePackets += 1 }
        }

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 0)) == nil)
        #expect(cursor.releasePoints.count == 1)
        #expect(releasePackets == 1)

        // The monitor's own edge path can no longer fire: the release above
        // closed the generation, so its `latestHostPositionIsCurrent` guard is
        // already false.
        #expect(!controller.releaseAtTrackedRelativeEdge(deltaX: -400, deltaY: 0))
        controller.stopCapture()
        #expect(cursor.releasePoints.count == 1)
        #expect(releasePackets == 1)
    }

    @Test func aCrossingWhosePreconditionsLapsedIsDiscarded() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)

        // Raised against the edge the host was reporting a moment ago.
        #expect(controller.motionRouter.submit(
            deltaX: -9, deltaY: 0, from: .appKit) == .crossedEdge)
        // Then the host says the cursor is nowhere near that edge.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 32_768,
            y: 32_768))

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 4, deltaY: 4)) == nil)

        #expect(controller.isCapturing)
        #expect(cursor.releasePoints.isEmpty)
        #expect(controller.motionRouter.takePendingEdgeCrossing() == nil)
    }

    // MARK: - The second delta source

    /// The measured sign the whole GameController path hangs on. See
    /// ``StreamInputController/routedDeltaY(fromGameController:)``.
    @Test func aGameControllerDeltaYIsInvertedIntoServalsDownwardConvention() {
        #expect(StreamInputController.routedDeltaY(fromGameController: 3) == -3)
        #expect(StreamInputController.routedDeltaY(fromGameController: -3) == 3)
        #expect(StreamInputController.routedDeltaY(fromGameController: 0) == 0)
    }

    @Test func ordinaryMotionUsesGameControllerWheneverItIsAvailable() {
        #expect(StreamInputController.deltaSource(
            for: .ordinary, gameControllerAvailable: true) == .gameController)
        #expect(StreamInputController.deltaSource(
            for: .ordinary, gameControllerAvailable: false) == .appKit)
        #expect(StreamInputController.deltaSource(
            for: .absolute, gameControllerAvailable: true) == .appKit)
        #expect(StreamInputController.deltaSource(
            for: .normalized, gameControllerAvailable: true) == .appKit)
        #expect(StreamInputController.deltaSource(
            for: .suspended, gameControllerAvailable: true) == .appKit)
    }

    /// The normalized desktop transport has to agree with the local macOS
    /// cursor at every handoff, and absolute mode's input is a position
    /// `GCMouseInput` does not report. Neither is fed from GameController.
    @Test func absoluteAndNormalizedTransportsUseAppKit() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)

        controller.togglePointerModeOverride()
        #expect(controller.motionRouter.policy.transport == .absolute)
        #expect(controller.motionRouter.policy.deltaSource == .appKit)
        controller.togglePointerModeOverride()

        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 32_768,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)
        #expect(controller.motionRouter.policy.deltaSource == .appKit)
    }

    /// With another source authoritative the NSEvent monitor still runs its
    /// whole chain, and still must not deliver the sample a second time.
    @Test func theNSEventPathRunsItsChainButDoesNotSendForAnotherSource() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 32_768,
            y: 32_768))

        // Stands in for a GCMouse being attached, which a test cannot conjure.
        // Nothing else in the controller republishes between here and the
        // event below.
        var authoritative = controller.motionRouter.policy
        authoritative = PointerMotionRouter.PolicySnapshot(
            transport: authoritative.transport,
            deltaSource: .gameController,
            sensitivity: authoritative.sensitivity,
            hostEdges: authoritative.hostEdges,
            generation: authoritative.generation)
        controller.motionRouter.publish(authoritative)

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 7, deltaY: -3)) == nil)

        #expect(controller.motionRouter.submissionsIgnored == 1)
        #expect(sink.events.isEmpty)
        #expect(controller.isCapturing)
    }

    /// Step 4 is one of the five that keep running when GameController is
    /// authoritative, and it is the one that still hands the pointer back.
    @Test func theTrackedEdgeReleaseStillRunsForAnotherSource() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)

        let policy = controller.motionRouter.policy
        controller.motionRouter.publish(PointerMotionRouter.PolicySnapshot(
            transport: policy.transport,
            deltaSource: .gameController,
            sensitivity: policy.sensitivity,
            hostEdges: policy.hostEdges,
            generation: policy.generation))

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 0)) == nil)

        #expect(!controller.isCapturing)
        #expect(cursor.releasePoints.count == 1)
        #expect(sink.events.isEmpty)
    }

    @Test func normalizedDesktopMotionStaysOnTheMainActorChain() {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        controller.cursorSyncPacketSender = { _ in }
        controller.startCapture()
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 200, deltaY: -150)) == nil)

        // The virtual absolute cursor, not the ordinary relative packet, &
        // the router never saw a sample it owned.
        #expect(sink.events == [
            .absolutePosition(PointerPositionSample(normalizedTopLeftX: 0.5,
                                                    normalizedTopLeftY: 0.5)!),
            .relativeMotionAsPosition(RelativePointerDelta(x: 8_191, y: -8_191))
        ])
        #expect(controller.motionRouter.submissionsSent == 0)
    }

    // MARK: - One unit for game motion

    /// `NSEvent.deltaX` is points after the system's tracking speed &
    /// acceleration. `GCMouseInput` reports device counts, which that setting
    /// doesn't touch. The same counts ride the AppKit event as two `CGEvent`
    /// fields, so game motion is one unit whichever source sends it.
    @Test func gameMotionFromAppKitGoesOutInDeviceCounts() {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        capturedInAGame(controller)

        // Ten counts right & four up, which macOS accelerated to 30 & 12.
        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 30, deltaY: -12, counts: (10, -4))) == nil)
        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: 10, y: -4))
        ])
    }

    @Test func theUnacceleratedMovementIsReadFromTheEventsOwnFields() throws {
        let counts = try #require(StreamInputController.unacceleratedMotion(
            of: mouseMovedEvent(deltaX: 30, deltaY: -12, counts: (10, -4))))
        #expect(counts.deltaX == 10)
        #expect(counts.deltaY == -4)
        // One axis is enough to say the event carries them.
        let oneAxis = try #require(StreamInputController.unacceleratedMotion(
            of: mouseMovedEvent(deltaX: 0, deltaY: 9, counts: (0, 3))))
        #expect(oneAxis.deltaX == 0)
        #expect(oneAxis.deltaY == 3)
        // An event built without them has only its accelerated delta.
        #expect(StreamInputController.unacceleratedMotion(
            of: mouseMovedEvent(deltaX: 30, deltaY: -12)) == nil)
    }

    /// The desktop transport has to land where the local macOS cursor would,
    /// so it keeps the accelerated points & ignores the counts.
    @Test func desktopMotionKeepsTheAcceleratedPoints() {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        controller.cursorSyncPacketSender = { _ in }
        controller.startCapture()
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)

        #expect(controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 200, deltaY: -150, counts: (70, -50))) == nil)
        #expect(sink.events.last
            == .relativeMotionAsPosition(RelativePointerDelta(x: 8_191, y: -8_191)))
    }

    // MARK: - GameController going quiet, through the controller

    /// The hand stops, the main thread is 150 ms behind, & 150 AppKit
    /// samples from before the stop drain while GameController's count stands
    /// still. None of them is evidence, because GameController delivered
    /// after every one of them happened.
    @Test func aLateMainThreadDoesNotMoveGameInputOffGameController() {
        let sink = RecordingPointerEventSink()
        let coalescing = DetachedMouseCoalescing()
        let controller = makeController(pointerSink: sink, mouseCoalescing: coalescing)
        defer { controller.endGuarding() }
        var lines: [String] = []
        controller.onMotionSwitchLogged = { lines.append($0) }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        controller.appIsActiveOverride = { true }
        // An 8 kHz mouse that delivered until the hand stopped at 1000.000.
        controller.gameControllerActivityOverride = {
            GCMouseActivity(deltas: 8_000, lastDeltaAt: 1_000, runStartedAt: 999)
        }
        capturedInAGame(controller)
        #expect(controller.motionRouter.policy.deltaSource == .gameController)

        for step in 0...150 {
            now = milliseconds(1_000_000 + step)
            #expect(controller.handleLocalEvent(mouseMovedEvent(
                deltaX: 3, deltaY: 0, counts: (1, 0),
                timestamp: milliseconds(999_850 + step))) == nil)
        }

        #expect(controller.motionRouter.policy.deltaSource == .gameController)
        #expect(sink.events.isEmpty)
        #expect(lines.isEmpty)
        #expect(controller.motionRouter.submissionsIgnored == 151)
        // And AppKit was never asked for every event.
        #expect(coalescing.isEnabled)
    }

    /// A GameController that lists the mouse & delivers nothing. The 100 ms
    /// of movement that proved it comes back as one delta, in counts, & the
    /// handover is one log line.
    @Test func aSilentGameControllerHandsItsRunToAppKitInOneDelta() throws {
        let sink = RecordingPointerEventSink()
        let coalescing = DetachedMouseCoalescing()
        let controller = makeController(pointerSink: sink, mouseCoalescing: coalescing)
        defer { controller.endGuarding() }
        var lines: [String] = []
        controller.onMotionSwitchLogged = { lines.append($0) }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        controller.appIsActiveOverride = { true }
        controller.gameControllerActivityOverride = {
            GCMouseActivity(deltas: 40, lastDeltaAt: 900, runStartedAt: 899)
        }
        capturedInAGame(controller)
        #expect(controller.motionRouter.policy.deltaSource == .gameController)
        #expect(coalescing.isEnabled)

        // 150 ms of a 1 kHz mouse, the main thread 2 ms behind.
        for step in 0..<150 {
            now = milliseconds(1_000_002 + step)
            #expect(controller.handleLocalEvent(mouseMovedEvent(
                deltaX: 3, deltaY: -3, counts: (1, -1),
                timestamp: milliseconds(1_000_000 + step))) == nil)
        }

        #expect(controller.motionRouter.policy.deltaSource == .appKit)
        // Every count, once: the run in one delta, then a delta a sample.
        let sent = sink.events.compactMap { event -> RelativePointerDelta? in
            if case .relativeMotion(let delta) = event { return delta }
            return nil
        }
        #expect(sent.count == sink.events.count)
        #expect(sent.reduce(0) { $0 + Int($1.x) } == 150)
        #expect(sent.reduce(0) { $0 + Int($1.y) } == -150)
        let run = try #require(sent.first)
        #expect(run.x >= 100 && run.x <= 102)
        #expect(sent.dropFirst().allSatisfy { $0 == RelativePointerDelta(x: 1, y: -1) })

        #expect(lines.count == 1)
        let line = try #require(lines.first)
        #expect(line.hasPrefix(
            "pointer motion gamecontroller->macos reason=gamecontroller-silent main-late-ms=2.0 gc-deltas=0/40 macos-samples=\(run.x) span-ms=10"))
        #expect(line.contains("carried=(\(run.x),\(-Int(run.x)))"))
        // One event per device report from the second sample of the run, so
        // the sum is the device's & not a merged event's last report.
        #expect(!coalescing.isEnabled)
    }

    /// And the way back. GameController starts delivering with the main
    /// thread 30 ms behind. It takes over after 50 ms, AppKit sends every
    /// sample that happened before that moment, & none after.
    @Test func aRevivedGameControllerTakesOverAtOneMoment() throws {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        var lines: [String] = []
        controller.onMotionSwitchLogged = { lines.append($0) }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        controller.appIsActiveOverride = { true }
        var activity = GCMouseActivity(deltas: 40, lastDeltaAt: 900, runStartedAt: 899)
        controller.gameControllerActivityOverride = { activity }
        capturedInAGame(controller)
        for step in 0..<150 {
            now = milliseconds(1_000_002 + step)
            _ = controller.handleLocalEvent(mouseMovedEvent(
                deltaX: 3, deltaY: 0, counts: (1, 0),
                timestamp: milliseconds(1_000_000 + step)))
        }
        #expect(controller.motionRouter.policy.deltaSource == .appKit)
        let sentWhileSilent = sink.events.count

        // A 125 Hz trackpad from 1001.000, each report on both paths.
        // GameController's handler runs at once. AppKit's copy waits 30 ms.
        var fromGameController = 0
        var pending: [Int] = []
        for report in stride(from: 0, through: 400, by: 8) {
            pending.append(report)
            // GameController's copy, on its own queue.
            activity = GCMouseActivity(deltas: activity.deltas + 1,
                                       lastDeltaAt: milliseconds(1_001_000 + report),
                                       runStartedAt: 1_001)
            if controller.motionRouter.submit(
                deltaX: 1, deltaY: 0, from: .gameController) == .sent {
                fromGameController += 1
            }
            // AppKit's copies that have waited their 30 ms by now.
            while let oldest = pending.first, oldest + 30 <= report {
                pending.removeFirst()
                now = milliseconds(1_001_000 + report)
                _ = controller.handleLocalEvent(mouseMovedEvent(
                    deltaX: 3, deltaY: 0, counts: (1, 0),
                    timestamp: milliseconds(1_001_000 + oldest)))
            }
        }
        for oldest in pending {
            now = milliseconds(1_001_430)
            _ = controller.handleLocalEvent(mouseMovedEvent(
                deltaX: 3, deltaY: 0, counts: (1, 0),
                timestamp: milliseconds(1_001_000 + oldest)))
        }

        #expect(controller.motionRouter.policy.deltaSource == .gameController)
        // 51 reports, each to the host once.
        let fromAppKit = sink.events.count - sentWhileSilent - fromGameController
        #expect(fromGameController > 0)
        #expect(fromAppKit > 0)
        #expect(fromGameController + fromAppKit == 51)
        // Back within 50 ms & one trackpad report, not 400 ms.
        #expect(fromAppKit <= 8)

        #expect(lines.count == 2)
        let line = try #require(lines.last)
        #expect(line.hasPrefix(
            "pointer motion macos->gamecontroller reason=gamecontroller-delivering main-late-ms=3"))
        #expect(!line.contains("carried"))
    }

    @Test func aMotionSwitchLineNamesTheReasonTheLatenessAndBothCounts() {
        let fellBack = StreamInputController.motionSwitchLine(
            from: .gameControllerCounts, to: .appKitCounts,
            reason: "gamecontroller-silent",
            sinceMovement: 0.0031, heldFor: nil,
            flip: GameControllerSilence.Flip(
                mainLateness: 0.0031, appKitSamples: 13,
                gameControllerDeltas: 0, gameControllerDeltasInAll: 18_230,
                span: 0.104, carriedX: 41, carriedY: -7))
        #expect(fellBack == "pointer motion gamecontroller->macos reason=gamecontroller-silent main-late-ms=3.1 gc-deltas=0/18230 macos-samples=13 span-ms=104 carried=(41,-7) since-movement-ms=3")

        let revived = StreamInputController.motionSwitchLine(
            from: .appKitCounts, to: .gameControllerCounts,
            reason: "gamecontroller-delivering",
            sinceMovement: nil, heldFor: nil,
            flip: GameControllerSilence.Flip(
                mainLateness: 0.001, appKitSamples: 412,
                gameControllerDeltas: 7, gameControllerDeltasInAll: 18_237,
                span: 0.052))
        #expect(revived == "pointer motion macos->gamecontroller reason=gamecontroller-delivering main-late-ms=1.0 gc-deltas=7/18237 macos-samples=412 span-ms=52")

        let held = StreamInputController.motionSwitchLine(
            from: .gameControllerCounts, to: .desktop,
            reason: "host-cursor-visible",
            sinceMovement: 0.212, heldFor: 0.18, flip: nil)
        #expect(held == "pointer motion gamecontroller->desktop reason=host-cursor-visible since-movement-ms=212 held-ms=180")
    }

    // MARK: - One law per movement

    /// A game shows its cursor while the hand is moving: a menu opened. Game
    /// motion is counts & desktop motion is accelerated points over the
    /// viewport, so switching now would change how far the rest of the
    /// movement goes. Relative motion on a visible desktop is correct, so the
    /// switch waits for the hand to pause.
    @Test func aSwitchTowardTheDesktopWaitsForTheMovementToEnd() throws {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        var lines: [String] = []
        controller.onMotionSwitchLogged = { lines.append($0) }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        capturedInAGame(controller)

        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 7, deltaY: 0, timestamp: milliseconds(1_000_000))) == nil)
        // 8 ms later the host says the cursor is visible at (0.25, 0.5).
        now = milliseconds(1_000_008)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 2, x: 16_384, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .ordinary)

        // The movement carries on, relative, & the host cursor with it.
        for step in 1...5 {
            now = milliseconds(1_000_008 + step * 8)
            #expect(controller.handleLocalEvent(mouseMovedEvent(
                deltaX: 7, deltaY: 0, timestamp: now)) == nil)
        }
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 3, x: 20_000, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .ordinary)
        #expect(sink.events == Array(
            repeating: .relativeMotion(RelativePointerDelta(x: 7, y: 0)), count: 6))
        #expect(lines.isEmpty)

        // The hand pauses for 60 ms. The next sample opens a new movement,
        // & all of it is desktop motion, seeded from where the host cursor
        // got to while the switch waited.
        now = milliseconds(1_000_108)
        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 80, deltaY: 0, timestamp: now)) == nil)
        #expect(controller.motionRouter.policy.transport == .normalized)
        #expect(Array(sink.events.suffix(2)) == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: Double(20_000) / 65_535,
                normalizedTopLeftY: Double(32_768) / 65_535)!),
            .relativeMotionAsPosition(RelativePointerDelta(x: 3_276, y: 0))
        ])
        let line = try #require(lines.first)
        #expect(lines.count == 1)
        #expect(line == "pointer motion macos->desktop reason=host-cursor-visible since-movement-ms=60 held-ms=100")
    }

    /// With nothing moving, the same switch is taken at once.
    @Test func aSwitchTowardTheDesktopIsImmediateWhenTheHandIsStill() {
        let controller = makeController()
        defer { controller.endGuarding() }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        capturedInAGame(controller)
        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 7, deltaY: 0, timestamp: now)) == nil)

        // 55 ms after the last sample, past the 50 ms that separates two
        // movements.
        now = milliseconds(1_000_055)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 2, x: 16_384, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)
    }

    /// A host report after the pause takes a waiting switch too, so a hand
    /// that stopped doesn't have to move again first.
    @Test func aWaitingSwitchIsTakenByTheFirstHostReportAfterThePause() {
        let controller = makeController()
        defer { controller.endGuarding() }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        capturedInAGame(controller)
        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 7, deltaY: 0, timestamp: now)) == nil)
        now = milliseconds(1_000_008)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 2, x: 16_384, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .ordinary)

        now = milliseconds(1_000_500)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 3, x: 16_384, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)
    }

    /// The other direction doesn't wait. A game that hides the cursor in the
    /// middle of a movement reads raw input from that moment, & positions
    /// sent to it until the hand paused would be misread. Capture comes
    /// first, & the switch is logged as one taken mid-movement.
    @Test func aSwitchTowardTheGameIsTakenMidMovementAndLogged() throws {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        var lines: [String] = []
        controller.onMotionSwitchLogged = { lines.append($0) }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        capturedInAGame(controller)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 2, x: 16_384, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)
        #expect(lines == ["pointer motion macos->desktop reason=host-cursor-visible"])

        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 80, deltaY: 0, timestamp: now)) == nil)
        now = milliseconds(1_000_004)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden | CursorSyncFlags.cursorClipped,
            generation: 1, sequence: 3, x: 32_768, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .ordinary)
        #expect(lines.last == "pointer motion desktop->macos reason=host-cursor-hidden+clipped since-movement-ms=4")

        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 9, deltaY: 0, timestamp: now)) == nil)
        #expect(sink.events.last == .relativeMotion(RelativePointerDelta(x: 9, y: 0)))
    }

    /// The first law of a capture isn't a switch, & neither is the pointer
    /// leaving.
    @Test func startingAndEndingACaptureLogNoSwitch() {
        let controller = makeController()
        var lines: [String] = []
        controller.onMotionSwitchLogged = { lines.append($0) }
        capturedInAGame(controller)
        controller.stopCapture()
        controller.endGuarding()
        #expect(lines.isEmpty)
    }

    // MARK: - Mouse coalescing

    @Test func mouseEventsAreMergedUnlessAppKitIsSendingDeviceCounts() {
        typealias Policy = PointerMotionRouter.PolicySnapshot
        // The one case that needs every event: a merged event's unaccelerated
        // movement is its last report's alone.
        #expect(!StreamInputController.coalescesMouseEvents(
            under: Policy(transport: .ordinary, deltaSource: .appKit)))
        // GameController is the source, & each AppKit event is discarded.
        #expect(StreamInputController.coalescesMouseEvents(
            under: Policy(transport: .ordinary, deltaSource: .gameController)))
        // A merged event's `deltaX` & `deltaY` are the sum.
        #expect(StreamInputController.coalescesMouseEvents(
            under: Policy(transport: .normalized, deltaSource: .appKit)))
        // Only the newest position matters.
        #expect(StreamInputController.coalescesMouseEvents(
            under: Policy(transport: .absolute, deltaSource: .appKit)))
        #expect(StreamInputController.coalescesMouseEvents(
            under: Policy(transport: .suspended, deltaSource: .appKit)))
    }

    @Test func coalescingFollowsTheTransportAndIsPutBackWhenCaptureEnds() {
        let coalescing = DetachedMouseCoalescing()
        // Something else in the process had turned it off. That's what the
        // release has to restore, not the system default.
        coalescing.isEnabled = false
        let controller = makeController(mouseCoalescing: coalescing)
        defer { controller.endGuarding() }

        // A game with no GameController mouse: AppKit sends device counts.
        capturedInAGame(controller)
        #expect(!coalescing.isEnabled)

        // The desktop.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 2, x: 16_384, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)
        #expect(coalescing.isEnabled)

        // Back in the game, then absolute mode.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, flags: CursorSyncFlags.cursorHidden,
            generation: 1, sequence: 3, x: 16_384, y: 32_768))
        #expect(!coalescing.isEnabled)
        controller.togglePointerModeOverride()
        #expect(controller.motionRouter.policy.transport == .absolute)
        #expect(coalescing.isEnabled)

        controller.stopCapture()
        #expect(!coalescing.isEnabled)
    }

    @Test func coalescingIsOnWhileGameControllerSendsGameMotion() {
        let coalescing = DetachedMouseCoalescing()
        coalescing.isEnabled = false
        let controller = makeController(mouseCoalescing: coalescing)
        defer { controller.endGuarding() }
        controller.gameControllerActivityOverride = {
            GCMouseActivity(deltas: 500, lastDeltaAt: .greatestFiniteMagnitude,
                            runStartedAt: 1)
        }
        capturedInAGame(controller)
        #expect(controller.motionRouter.policy.deltaSource == .gameController)
        #expect(coalescing.isEnabled)

        controller.stopCapture()
        #expect(!coalescing.isEnabled)
    }

    // MARK: - The viewport on the motion path

    /// Resolving the viewport asks AppKit to convert the content view's
    /// bounds to the screen, so it isn't asked once per desktop sample, at
    /// the mouse's report rate.
    @Test func theViewportIsResolvedOncePerChangeNotOncePerSample() {
        let controller = makeController()
        defer { controller.endGuarding() }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        var viewport = CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        var resolved = 0
        controller.cursorSyncPacketSender = { _ in }
        controller.cursorCaptureViewportProvider = {
            resolved += 1
            return viewport
        }
        controller.startCapture()
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, generation: 1, x: 32_768, y: 32_768))
        #expect(controller.motionRouter.policy.transport == .normalized)

        resolved = 0
        for _ in 0..<200 {
            #expect(controller.handleCursorSynchronizedRelativeMotion(
                deltaX: 1, deltaY: 0))
        }
        #expect(resolved == 1)
        #expect(abs((controller.cursorSync.clientCursorPosition?.x ?? 0) - 0.75) < 1e-9)

        // A host report republishes the policy, & the viewport with it.
        viewport = CGRect(x: -20_000, y: -20_000, width: 400, height: 600)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 1, x: 32_768, y: 32_768))
        resolved = 0
        #expect(controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 40, deltaY: 0))
        #expect(resolved == 1)
        #expect(abs((controller.cursorSync.clientCursorPosition?.x ?? 0) - 0.85) < 1e-9)

        // So does replacing the provider, which the window does on every
        // layout pass.
        controller.cursorCaptureViewportProvider = {
            resolved += 1
            return CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        resolved = 0
        #expect(controller.handleCursorSynchronizedRelativeMotion(
            deltaX: -80, deltaY: 0))
        #expect(resolved == 1)
        #expect(abs((controller.cursorSync.clientCursorPosition?.x ?? 0) - 0.75) < 1e-9)

        // And age, for a provider whose answer moved without any of those.
        now = milliseconds(1_000_600)
        resolved = 0
        #expect(controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 0, deltaY: 1))
        #expect(resolved == 1)
    }

    // MARK: - Wheel

    /// The notch count comes off the event's raw delta, read from the
    /// `CGEvent` behind it.
    @Test func aWheelEventsRawCountReachesTheHost() {
        let sink = RecordingPointerEventSink()
        let controller = makeController(pointerSink: sink)
        defer { controller.endGuarding() }
        capturedInAGame(controller)

        // Three notches in one report, accelerated to nine lines.
        #expect(controller.handleLocalEvent(wheelEvent(lines: 9, notches: 3)) == nil)
        // No raw count: one notch.
        #expect(controller.handleLocalEvent(wheelEvent(lines: -9, notches: 0)) == nil)
        #expect(sink.events == [.verticalScroll(3), .verticalScroll(-1)])
    }
}

/// How short of a parking warp a sample may fall & still be carrying it.
@Suite struct RelativeMotionRebaseTests {
    /// A flat 32 points of slack is longer than a short debt, so any sample
    /// would claim it. A 20-point debt would come off a 1-point nudge that
    /// never contained the warp, & the cursor would jump 19 points the other
    /// way.
    @Test func aShortDebtIsNotClaimedByASampleThatCannotContainIt() {
        let debt = RelativeMotionRebase(deltaX: 20, deltaY: 0)
        #expect(!debt.isCarried(byDeltaX: 1, deltaY: 0))
        #expect(!debt.isCarried(byDeltaX: -3, deltaY: 0))
        #expect(!debt.isCarried(byDeltaX: 0, deltaY: 9))
        #expect(!debt.isCarried(byDeltaX: 9.9, deltaY: 0))
        // The event that does carry it: the warp, & the hand's own movement
        // either way inside the same sample.
        #expect(debt.isCarried(byDeltaX: 20, deltaY: 0))
        #expect(debt.isCarried(byDeltaX: 23, deltaY: -2))
        #expect(debt.isCarried(byDeltaX: 14, deltaY: 1))
    }

    @Test func theSlackIsHalfTheDebtUpToThirtyTwoPoints() {
        #expect(RelativeMotionRebase.slack(forDebtOfLength: 4) == 2)
        #expect(RelativeMotionRebase.slack(forDebtOfLength: 29) == 14.5)
        #expect(RelativeMotionRebase.slack(forDebtOfLength: 64) == 32)
        #expect(RelativeMotionRebase.slack(forDebtOfLength: 800) == 32)
    }

    /// The two cases the slack was sized on still come out the same way.
    @Test func theRecordedCasesStillHold() {
        // The largest real shortfall on the tapes: 2 points against 29.
        #expect(RelativeMotionRebase(deltaX: 29, deltaY: 0)
            .isCarried(byDeltaX: 27, deltaY: 0))
        // The smallest false claim: a 1-point sample against 80.
        #expect(!RelativeMotionRebase(deltaX: 80, deltaY: 0)
            .isCarried(byDeltaX: 1, deltaY: 0))
        #expect(!RelativeMotionRebase(deltaX: -464, deltaY: -16)
            .isCarried(byDeltaX: -1, deltaY: 0))
        #expect(RelativeMotionRebase(deltaX: -124, deltaY: 30)
            .isCarried(byDeltaX: -122, deltaY: 30))
    }

    /// Through the controller: a short parking debt & a slow first nudge. The
    /// nudge goes to the host as it is, & the debt, which nothing carried,
    /// is retired without touching a later movement.
    @MainActor
    @Test func aSlowNudgeAfterAShortParkingWarpDoesNotJump() {
        let sink = RecordingPointerEventSink()
        let cursor = ReleaseRecorder()
        cursor.rebase = RelativeMotionRebase(deltaX: 20, deltaY: 0)
        let controller = makeController(cursor: cursor, pointerSink: sink)
        defer { controller.endGuarding() }
        var now = milliseconds(1_000_000)
        controller.uptimeOverride = { now }
        controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        controller.cursorSyncPacketSender = { _ in }
        controller.startCapture()
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, flags: CursorSyncFlags.cursorHidden,
            generation: 1, x: 32_768, y: 32_768))
        #expect(controller.isCapturing)

        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 1, deltaY: 0, timestamp: now)) == nil)
        #expect(sink.events == [.relativeMotion(RelativePointerDelta(x: 1, y: 0))])

        now = milliseconds(1_000_200)
        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 2, deltaY: 0, timestamp: now)) == nil)
        #expect(controller.handleLocalEvent(mouseMovedEvent(
            deltaX: 25, deltaY: 0, timestamp: now)) == nil)
        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: 1, y: 0)),
            .relativeMotion(RelativePointerDelta(x: 2, y: 0)),
            .relativeMotion(RelativePointerDelta(x: 25, y: 0))
        ])
    }
}

/// A capture with the host cursor hidden in the middle of its desktop: the
/// ordinary relative game transport, with no edge in play.
@MainActor
private func capturedInAGame(_ controller: StreamInputController) {
    controller.cursorCaptureViewportProvider = {
        CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
    }
    controller.cursorSyncPacketSender = { _ in }
    controller.startCapture()
    controller.receiveCursorSyncPacket(CursorSyncPacket(
        kind: .acquireAck,
        flags: CursorSyncFlags.cursorHidden,
        generation: 1,
        x: 32_768,
        y: 32_768))
    #expect(controller.motionRouter.policy.transport == .ordinary)
}

/// Seconds from whole milliseconds, so a time built twice is the same double
/// both times & "at or before" means what it says.
private func milliseconds(_ value: Int) -> TimeInterval {
    Double(value) / 1_000
}

@MainActor
private func makeController(
    cursor: any CursorCapturing = ReleaseRecorder(),
    pointerSink: any PointerEventSink = RecordingPointerEventSink(),
    mouseCoalescing: any MouseCoalescingSwitching = DetachedMouseCoalescing(),
    streamWindowIsKey: (@MainActor () -> Bool)? = nil
) -> StreamInputController {
    let controller = StreamInputController(
        sendKeyboardEvent: { _, _, _ in },
        sendMouseButtonEvent: { _, _ in },
        cursor: cursor,
        mouseCoalescing: mouseCoalescing,
        pointerSink: pointerSink,
        cursorTarget: { nil },
        streamWindowIsKey: streamWindowIsKey)
    // `pinnedHostEdges` publishes an empty set while a mouse button is down,
    // and the button state it reads is the window server's rather than this
    // controller's: a click anywhere in the session counts. Left live, every
    // edge assertion below silently depends on whether the person running the
    // suite was clicking at that moment. Pinned rather than relaxed, because
    // "no button held" is the state these tests mean to describe.
    controller.pressedMouseButtonsOverride = { 0 }
    // Same reasoning for the pointer, which `startCapture()` samples to decide
    // whether it has a local point to acquire from. Far outside every viewport
    // here, so the non-local path these tests are written against is taken
    // whatever the real pointer is doing.
    controller.macPointerLocationOverride = { CGPoint(x: -100_000, y: -100_000) }
    // And the third live read: the first capture in a process starts
    // GameController's HID enumeration, which finishes about 100 ms later and
    // then names GameController the authoritative delta source for every
    // controller in the process. The router drops AppKit samples as duplicates
    // from that point on, which is what silently emptied `sink.events` in the
    // tests below. `ordinaryMotionUsesGameControllerWheneverItIsAvailable`
    // covers the other branch of that decision.
    controller.suppressesGameControllerMouse = true
    return controller
}

/// Records where a release put the cursor, and keeps the tests off the real
/// one: the shared `CursorCapture` would hide and disassociate the pointer of
/// whatever Mac is running them.
private final class ReleaseRecorder: @unchecked Sendable, CursorCapturing {
    private let lock = NSLock()
    private var recorded: [CGPoint?] = []
    private var parkingRebase: RelativeMotionRebase?

    var releasePoints: [CGPoint?] {
        lock.withLock { recorded }
    }

    /// The warp the next capture reports having made, once. Nil for none.
    var rebase: RelativeMotionRebase? {
        get { lock.withLock { parkingRebase } }
        set { lock.withLock { parkingRebase = newValue } }
    }

    func beginCapture(association: CursorCaptureAssociation,
                      at target: CursorCaptureTarget?,
                      tracksRelativeMotion: Bool) -> RelativeMotionRebase? {
        lock.withLock {
            defer { parkingRebase = nil }
            return parkingRebase
        }
    }

    func release(atAppKitScreenPoint point: CGPoint?) {
        lock.withLock { recorded.append(point) }
    }
}

/// A motion event carrying the deltas, which `NSEvent.mouseEvent` cannot set.
///
/// `counts` is the unaccelerated movement a real device event carries beside
/// its accelerated delta. `timestamp` is when the movement happened, in
/// seconds since boot; left out, the event is stamped as it's built.
private func mouseMovedEvent(deltaX: Int64,
                             deltaY: Int64,
                             counts: (x: Double, y: Double)? = nil,
                             timestamp: TimeInterval? = nil) -> NSEvent {
    let event = CGEvent(
        mouseEventSource: nil,
        mouseType: .mouseMoved,
        mouseCursorPosition: .zero,
        mouseButton: .left)!
    event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
    event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
    if let counts {
        event.setDoubleValueField(.eventUnacceleratedPointerMovementX, value: counts.x)
        event.setDoubleValueField(.eventUnacceleratedPointerMovementY, value: counts.y)
    }
    if let timestamp {
        event.timestamp = UInt64((timestamp * Double(NSEC_PER_SEC)).rounded())
    }
    return NSEvent(cgEvent: event)!
}

/// A wheel event scrolling `lines` vertically after acceleration, with the
/// device's own notch count in its raw delta. Zero leaves the raw delta out.
private func wheelEvent(lines: Int32, notches: Double) -> NSEvent {
    let event = CGEvent(
        scrollWheelEvent2Source: nil,
        units: .line,
        wheelCount: 1,
        wheel1: lines,
        wheel2: 0,
        wheel3: 0)!
    if notches != 0 {
        event.setDoubleValueField(.scrollWheelEventRawDeltaAxis1, value: notches)
    }
    return NSEvent(cgEvent: event)!
}

private func mouseButtonEvent(_ type: NSEvent.EventType,
                              buttonNumber _: Int) -> NSEvent {
    NSEvent.mouseEvent(
        with: type,
        location: .zero,
        modifierFlags: [],
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        eventNumber: 0,
        clickCount: 1,
        pressure: 1)!
}

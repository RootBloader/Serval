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

        // The host's next report is what asks the gate again.
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 32_768))
        #expect(controller.motionRouter.policy.hostEdges == [.left])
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

    /// GameController going quiet while AppKit keeps reporting movement is
    /// the only thing that moves game input off it, and it takes a sustained
    /// run: a live 125 Hz trackpad delivers a dozen deltas in the same span.
    @Test func gameControllerIsSilentOnlyAfterASustainedRunWithoutDeltas() {
        var silence = GameControllerSilence()
        // Seven samples over 120 ms: long enough, but too few.
        var verdicts: [Bool] = []
        for step in 0..<7 {
            verdicts.append(silence.appKitMoved(gameControllerDeltas: 40,
                                                at: 1 + Double(step) * 0.02))
        }
        #expect(verdicts == Array(repeating: false, count: 7))
        // The eighth makes it silence.
        let eighth = silence.appKitMoved(gameControllerDeltas: 40, at: 1.14)
        #expect(eighth)

        // A delivered delta starts the run over.
        silence.reset()
        verdicts = []
        for step in 0..<10 {
            verdicts.append(silence.appKitMoved(gameControllerDeltas: step < 6 ? 40 : 41,
                                                at: 2 + Double(step) * 0.02))
        }
        #expect(verdicts == Array(repeating: false, count: 10))

        // So does a pause longer than the span: two short bursts a second
        // apart are not one run.
        silence.reset()
        verdicts = []
        for step in 0..<5 {
            verdicts.append(silence.appKitMoved(gameControllerDeltas: 41,
                                                at: 3 + Double(step) * 0.03))
        }
        for step in 0..<5 {
            verdicts.append(silence.appKitMoved(gameControllerDeltas: 41,
                                                at: 4.5 + Double(step) * 0.03))
        }
        #expect(verdicts == Array(repeating: false, count: 10))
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

    @Test func theSignSumsOnlyAccumulateWhileProfilingIsOn() {
        let controller = makeController()
        defer { controller.endGuarding() }
        capturedAtLeftEdge(controller)
        controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 32_768,
            y: 32_768))

        _ = controller.handleLocalEvent(mouseMovedEvent(deltaX: 0, deltaY: -5))
        #expect(controller.takeDeltaSignSums() == MotionDeltaSignSums())

        controller.recordsDeltaSignSums = true
        _ = controller.handleLocalEvent(mouseMovedEvent(deltaX: 0, deltaY: -5))
        _ = controller.handleLocalEvent(mouseMovedEvent(deltaX: 0, deltaY: -2))
        let sums = controller.takeDeltaSignSums()
        #expect(sums.appKit == -7)
        #expect(sums.gameController == 0)
        // Taking it starts the window over.
        #expect(controller.takeDeltaSignSums() == MotionDeltaSignSums())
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

        // The virtual absolute cursor, not the ordinary relative packet, and
        // the router never saw a sample it owned.
        #expect(sink.events == [
            .absolutePosition(PointerPositionSample(normalizedTopLeftX: 0.5,
                                                    normalizedTopLeftY: 0.5)!),
            .relativeMotionAsPosition(RelativePointerDelta(x: 8_191, y: -8_191))
        ])
        #expect(controller.motionRouter.submissionsSent == 0)
    }
}

@MainActor
private func makeController(
    cursor: any CursorCapturing = ReleaseRecorder(),
    pointerSink: any PointerEventSink = RecordingPointerEventSink(),
    streamWindowIsKey: (@MainActor () -> Bool)? = nil
) -> StreamInputController {
    let controller = StreamInputController(
        sendKeyboardEvent: { _, _, _ in },
        sendMouseButtonEvent: { _, _ in },
        cursor: cursor,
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

    var releasePoints: [CGPoint?] {
        lock.withLock { recorded }
    }

    func beginCapture(association: CursorCaptureAssociation,
                      at target: CursorCaptureTarget?,
                      tracksRelativeMotion: Bool) -> RelativeMotionRebase? { nil }

    func release(atAppKitScreenPoint point: CGPoint?) {
        lock.withLock { recorded.append(point) }
    }
}

/// A motion event carrying the deltas, which `NSEvent.mouseEvent` cannot set.
private func mouseMovedEvent(deltaX: Int64, deltaY: Int64) -> NSEvent {
    let event = CGEvent(
        mouseEventSource: nil,
        mouseType: .mouseMoved,
        mouseCursorPosition: .zero,
        mouseButton: .left)!
    event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
    event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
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

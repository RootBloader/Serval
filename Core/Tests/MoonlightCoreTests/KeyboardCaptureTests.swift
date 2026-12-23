import AppKit
import CMoonlight
import Foundation
import Testing
@testable import MoonlightCore

@Suite @MainActor struct KeyboardCaptureTests {
    /// Capture and release send ownership packets and nothing else. The
    /// streamed-cursor presentation command that used to bracket them is
    /// retired; see `CursorSyncPacketKind`.
    @Test func captureAndReleaseSendOnlyOwnershipPackets() {
        let fixture = makeController()
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }

        fixture.controller.cursorSyncTransportBecameReady()
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1))
        fixture.controller.stopCapture()
        fixture.controller.cursorSyncTransportWillClose()

        #expect(sent.map(\.kind) == [.acquire, .release])
        fixture.controller.endGuarding()
    }

    @Test func localCaptureDoesNotWarpTheMacCursorInEitherPointerMode() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 150, y: 500))
        let fixture = makeController(cursorTarget: target)

        fixture.controller.startCapture()
        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true)
        ])

        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .absolute)
        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true),
            CursorCaptureRecord(association: .associated,
                                target: nil,
                                tracksRelativeMotion: false)
        ])

        fixture.controller.stopCapture()
        #expect(fixture.cursor.releases == 1)
        fixture.controller.endGuarding()
    }

    @Test func cursorTargetPreservesTheAppKitGlobalPointUsedByEdgeRelease() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 150, y: 500))

        #expect(target.appKitScreenPoint == CGPoint(x: 150, y: 500))
    }

    @Test func focusCannotRecaptureWhileMissionControlOwnsTheRelease() {
        let expose = ControllableExposeWatch()
        let fixture = makeController(expose: expose)
        fixture.controller.startCapture()
        #expect(fixture.controller.isCapturing)

        expose.setShowing(true)
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.captures.count == 1)

        // AppKit emits these while Mission Control is still animating. The
        // shield-disappearance callback, not either focus notification, owns
        // the automatic way back into capture.
        fixture.controller.captureOnForeground()
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.captures.count == 1)

        expose.setShowing(false)
        fixture.controller.endGuarding()
    }

    @Test func firstCaptureOutsideTheViewportStillAcquiresCursorSync() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 500, y: 400))
        let fixture = makeController(cursorTarget: target)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }

        fixture.controller.startCapture()

        #expect(!fixture.controller.isCapturing)
        #expect(sent == [CursorSyncPacket(
            kind: .acquire,
            generation: 1,
            x: 32_768,
            y: 32_768)])
        #expect(fixture.cursor.captures.isEmpty)

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1))

        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.cursorSync.ownership == .windows(generation: 1))
        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: target,
                                tracksRelativeMotion: true)
        ])
        fixture.controller.endGuarding()
    }

    @Test func hoverCaptureRequestsOnceUntilThePointerLeaves() {
        let fixture = makeController()
        var requests = 0
        fixture.controller.onHoverCaptureRequest = {
            requests += 1
            fixture.controller.startCaptureFromHover()
        }

        // False while the capture is held: a hover capture holds the user's
        // own cursor, so the tracking view has to keep saying where it is.
        #expect(!fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 1)
        #expect(fixture.controller.isCapturing)

        fixture.controller.stopCapture()
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 1)

        #expect(!fixture.controller.updatePointerHover(
            inside: false, streamIsFrontmost: false))
        #expect(!fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 2)
        fixture.controller.endGuarding()
    }

    @Test func backgroundHoverCaptureClaimsOnlyPointerEvents() {
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(
            pointerSink: pointerSink,
            streamWindowIsKey: { false })
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.isCapturing)

        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 7, deltaY: -3)) != nil)
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: 7, y: -3))
        ])

        let key = keyEvent(.keyDown, keyCode: 0x00)
        #expect(fixture.controller.handleLocalEvent(key) != nil)
        #expect(fixture.recorder.keyboard.isEmpty)

        fixture.controller.stopCapture()
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 1, deltaY: 1)) != nil)
        fixture.controller.endGuarding()
    }

    @Test func backgroundHoverCaptureLeavesMacHotkeysAlone() {
        // The pointer belongs to the stream and the keyboard to another
        // application. A Control or Globe held for that application must not
        // switch off the macOS hotkeys because a mouse move arrived with the
        // flag on it: nothing here sees the key-up that would switch them back.
        let fixture = makeController(streamWindowIsKey: { false })
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.isCapturing)

        _ = fixture.controller.handleLocalEvent(
            mouseEvent(.mouseMoved, buttonNumber: 0, flags: [.control]))
        _ = fixture.controller.handleLocalEvent(
            mouseEvent(.mouseMoved, buttonNumber: 0, flags: [.function]))

        #expect(fixture.shortcuts.engagements == 0)
        fixture.controller.stopCapture()
        fixture.controller.endGuarding()
    }

    @Test func backgroundHoverClickPromotesFullCapture() {
        var streamWindowIsKey = false
        let fixture = makeController(
            streamWindowIsKey: { streamWindowIsKey })
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        var promotionRequests = 0
        fixture.controller.onBackgroundCapturePromotionRequest = {
            promotionRequests += 1
            streamWindowIsKey = true
        }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.handleLocalEvent(
            mouseEvent(.leftMouseDown, buttonNumber: 0)) == nil)
        #expect(promotionRequests == 1)
        #expect(fixture.recorder.mouse == [
            MouseRecord(action: CChar(BUTTON_ACTION_PRESS), button: BUTTON_LEFT)
        ])

        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x00)) == nil)
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x41])

        #expect(fixture.controller.handleLocalEvent(
            mouseEvent(.rightMouseDown, buttonNumber: 1)) == nil)
        #expect(promotionRequests == 1)
        fixture.controller.endGuarding()
    }

    /// A hover capture taken while another app is in front holds the real Mac
    /// cursor: the hide & the disassociation are both ignored in that state, so
    /// crossing a window that overlaps the video sends every event in between
    /// to that window's app. Resuming the deltas afterwards leaves the two
    /// cursors one detour apart, tracking each other from different places.
    @Test func aLoosePointerPutsTheHostCursorBackUnderIt() throws {
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(
            pointerSink: pointerSink,
            streamWindowIsKey: { false })
        var pointer = CGPoint(x: 500, y: 500)
        fixture.controller.macPointerLocationOverride = { pointer }
        fixture.controller.appIsActiveOverride = { false }
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 300, y: 400, width: 400, height: 200)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, generation: 1, x: 32_768, y: 32_768))
        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.cursorSync.clientCursorPosition
                == CGPoint(x: 0.5, y: 0.5))

        // Establish the last event time with ordinary motion. The live Mac
        // point already includes this event's delta, which must not be mistaken
        // for movement the accumulator missed.
        pointer = CGPoint(x: 507, y: 500)
        let continuousBefore = pointerSink.events.count
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 7, deltaY: 0, timestamp: 1)) != nil)
        pointer = CGPoint(x: 514, y: 500)
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 7, deltaY: 0, timestamp: 1.001)) != nil)

        // A pause is not missing movement. On the first event afterwards the
        // current seven-point delta accounts for the whole local displacement.
        pointer = CGPoint(x: 521, y: 500)
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 7, deltaY: 0, timestamp: 1.05)) != nil)
        #expect(!Array(pointerSink.events.dropFirst(continuousBefore)).contains {
            if case .absolutePosition = $0 { return true } else { return false }
        })
        let continuousPosition = try #require(
            fixture.controller.cursorSync.clientCursorPosition)
        #expect(abs(continuousPosition.x - 0.5525) < 0.000_001)
        #expect(continuousPosition.y == 0.5)

        // The hand then crosses an overlapping window: 80 points of movement
        // this process never saw, so the pointer lands somewhere the
        // accumulator does not know about. The first event back includes one
        // further point and arrives after a real event-time gap.
        pointer = CGPoint(x: 602, y: 500)
        let before = pointerSink.events.count
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 1, deltaY: 0, timestamp: 1.1)) != nil)

        #expect(Array(pointerSink.events.dropFirst(before)) == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: 0.755,
                normalizedTopLeftY: 0.5)!)
        ])
        #expect(fixture.controller.cursorSync.clientCursorPosition
                == CGPoint(x: 0.755, y: 0.5))
    }

    /// The same disagreement is normal for a focused capture, where the cursor
    /// really is parked & the accumulator is the one that moved. Realigning
    /// there would drag the host cursor back to the point of entry every time
    /// the user paused.
    @Test func aParkedPointerIsLeftAlone() {
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: pointerSink)
        fixture.controller.macPointerLocationOverride = { CGPoint(x: 500, y: 500) }
        fixture.controller.appIsActiveOverride = { true }
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 300, y: 400, width: 400, height: 200)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, generation: 1, x: 32_768, y: 32_768))
        #expect(fixture.controller.isCapturing)

        // A hundred points of accumulated motion the parked cursor did not
        // make. The host cursor stays where the accumulator put it.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 100, deltaY: 0)) != nil)
        #expect(fixture.controller.cursorSync.clientCursorPosition
                == CGPoint(x: 0.75, y: 0.5))
        let before = pointerSink.events.count
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 2, deltaY: 0)) != nil)
        #expect(!Array(pointerSink.events.dropFirst(before)).contains {
            if case .absolutePosition = $0 { return true } else { return false }
        })
    }

    /// The edge handoff places the cursor on the seam, which a loose pointer
    /// has already walked to. Warping it there anyway opens the window server's
    /// local-event suppression interval, and the call that closes it is ignored
    /// while the app is inactive, so the pointer stopped for a beat on the way
    /// out.
    @Test func aLooseEdgeHandoffLeavesThePointerWhereItIs() {
        let fixture = makeController(streamWindowIsKey: { false })
        let viewport = CGRect(x: 300, y: 400, width: 400, height: 200)
        fixture.controller.macPointerLocationOverride = { CGPoint(x: 500, y: 500) }
        fixture.controller.appIsActiveOverride = { false }
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, generation: 1, x: 32_768, y: 32_768))
        #expect(fixture.controller.isCapturing)

        // Out through the left border.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 0)) != nil)
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [nil])
    }

    /// An acquire the host never answers is one of the ways a stream ends: the
    /// host stopped responding, so nothing is coming. Engaging capture when the
    /// 400 ms timeout fires is right during a stream & wrong once the window
    /// has stopped being guarded, which is where the hidden cursor over the
    /// reconnect card came from.
    @Test func anAcquireThatOutlivesTheStreamDoesNotTakeThePointer() async throws {
        let fixture = makeController()
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.startCapture()
        #expect(!fixture.controller.isCapturing)

        // The stream ends while the acquire is still outstanding.
        fixture.controller.endGuarding()
        try await Task.sleep(for: .milliseconds(500))

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.captures.isEmpty)
    }

    /// A hover capture holds the real Mac cursor rather than a parked one, so
    /// the user can walk it onto a window that overlaps the video. Nothing
    /// else ends that capture: no AppKit event reaches a local monitor once
    /// another application owns the pointer, and the host cursor the occlusion
    /// probe consults freezes at the last uncovered point it was told about.
    @Test func hoverCaptureEndsWhenThePointerLeavesTheVideo() {
        let fixture = makeController(streamWindowIsKey: { false })
        var requests = 0
        fixture.controller.onHoverCaptureRequest = {
            requests += 1
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.isCapturing)

        fixture.controller.updatePointerHover(
            inside: false, streamIsFrontmost: false)
        #expect(!fixture.controller.isCapturing)
        // Released where the user is pointing, not warped to a host sample
        // taken before they left.
        #expect(fixture.cursor.releasePoints == [nil])

        // Coming back is a new entrance, which acquires again from the point
        // it re-entered at instead of resuming the old ownership.
        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(requests == 2)
        #expect(fixture.controller.isCapturing)
    }

    /// The same handover for a window that covers the pointer without the
    /// pointer crossing the video's own bounds.
    @Test func hoverCaptureEndsWhenAnotherWindowCoversThePointer() {
        let fixture = makeController(streamWindowIsKey: { false })
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.isCapturing)

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: false)
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [nil])
    }

    /// Leaving is the absence of events, so it cannot arrive as one. The watch
    /// asks the window server where the pointer is once the motion stops.
    @Test func theWatchHandsBackAPointerThatLeftWithoutAnEvent() {
        let fixture = makeController(streamWindowIsKey: { false })
        let mac = CGPoint(x: 500, y: 500)
        var pointerIsOverTheVideo = true
        fixture.controller.macPointerLocationOverride = { mac }
        fixture.controller.cursorCaptureViewportProvider = {
            pointerIsOverTheVideo
                ? CGRect(x: mac.x - 200, y: mac.y - 100, width: 400, height: 200)
                : CGRect(x: mac.x + 400, y: mac.y + 400, width: 400, height: 200)
        }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.isCapturing)

        fixture.controller.checkBackgroundPointerSurface()
        #expect(fixture.controller.isCapturing)

        pointerIsOverTheVideo = false
        fixture.controller.checkBackgroundPointerSurface()
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [nil])
    }

    /// The event-gap correction handles movement that resumes. This is the
    /// other half: if the hand stops before another event arrives, the existing
    /// background watch makes the final loose Mac position authoritative.
    @Test func theWatchRealignsAStoppedLoosePointerOnce() {
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(
            pointerSink: pointerSink,
            streamWindowIsKey: { false })
        fixture.controller.macPointerLocationOverride = {
            CGPoint(x: 500, y: 500)
        }
        fixture.controller.appIsActiveOverride = { false }
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 300, y: 400, width: 400, height: 200)
        }
        fixture.controller.cursorOcclusionProbeOverride = { _ in false }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, generation: 1, x: 32_768, y: 32_768))
        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 20, deltaY: 0))
        #expect(fixture.controller.cursorSync.clientCursorPosition
                == CGPoint(x: 0.55, y: 0.5))

        let before = pointerSink.events.count
        fixture.controller.checkBackgroundPointerSurface()
        #expect(Array(pointerSink.events.dropFirst(before)) == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: 0.5,
                normalizedTopLeftY: 0.5)!)
        ])
        #expect(fixture.controller.cursorSync.clientCursorPosition
                == CGPoint(x: 0.5, y: 0.5))

        fixture.controller.checkBackgroundPointerSurface()
        #expect(pointerSink.events.count == before + 1)
    }

    /// The stop-time guard belongs only to an inactive hover capture. A focused
    /// capture parks the Mac cursor, so sampling that point would drag Windows
    /// back to wherever capture began.
    @Test func theWatchDoesNotRealignAFocusedPointer() {
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(
            pointerSink: pointerSink,
            streamWindowIsKey: { false })
        fixture.controller.macPointerLocationOverride = {
            CGPoint(x: 500, y: 500)
        }
        fixture.controller.appIsActiveOverride = { true }
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 300, y: 400, width: 400, height: 200)
        }
        fixture.controller.cursorOcclusionProbeOverride = { _ in false }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, generation: 1, x: 32_768, y: 32_768))
        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 20, deltaY: 0))

        let before = pointerSink.events.count
        fixture.controller.checkBackgroundPointerSurface()
        #expect(pointerSink.events.count == before)
        #expect(fixture.controller.cursorSync.clientCursorPosition
                == CGPoint(x: 0.55, y: 0.5))
    }

    /// A focused capture parks its cursor, so its releases still place one.
    @Test func aFocusedCaptureStillPlacesTheCursorItParked() {
        let fixture = makeController()
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.cursorOcclusionProbeOverride = { _ in true }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        fixture.controller.checkBackgroundPointerSurface()
        #expect(fixture.controller.isCapturing)

        uptime += 2
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 1, x: 16_384, y: 32_768))
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints != [nil])
    }

    /// The video draws behind a transparent title bar, so the band the title
    /// bar occupies is also the top of the picture. Reaching for it to move the
    /// window must not cost the pointer — but the entrance is not spent there
    /// either, so carrying on down into the video still captures.
    @Test func hoverDoesNotArmInsideTheTitleBarBand() {
        let fixture = makeController(streamWindowIsKey: { false })
        let band = CGRect(x: 100, y: 772, width: 800, height: 28)
        var pointer = CGPoint(x: 500, y: 785)
        fixture.controller.macPointerLocationOverride = { pointer }
        fixture.controller.cursorCaptureTitleBarBandProvider = { band }
        var requests = 0
        fixture.controller.onHoverCaptureRequest = {
            requests += 1
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        // Along the title bar, repeatedly: no capture, and no entrance spent.
        for x in stride(from: 300.0, through: 700.0, by: 100.0) {
            pointer = CGPoint(x: x, y: 785)
            #expect(!fixture.controller.updatePointerHover(
                inside: true, streamIsFrontmost: true))
        }
        #expect(requests == 0)
        #expect(!fixture.controller.isCapturing)

        // Just below the title bar is still reaching for it. AppKit gives the
        // band's own events to the title bar, so this is where the first hover
        // of an entrance from above actually lands.
        pointer = CGPoint(x: 500, y: 760)
        #expect(!fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 0)
        #expect(!fixture.controller.isCapturing)

        // Clear of it, on the same entrance.
        pointer = CGPoint(x: 500, y: 730)
        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(requests == 1)
        #expect(fixture.controller.isCapturing)
    }

    /// The picture's own outer seam is a place to leave through, not to
    /// acquire from. A point there normalizes to an exact desktop edge, and
    /// Cursor Sync hands the cursor back on the first outward movement, so a
    /// pointer resting on the seam acquired and released once per entrance —
    /// each one pinning the Windows cursor to the edge of that desktop.
    @Test func hoverDoesNotArmOnTheVideosOwnSeam() {
        let fixture = makeController(streamWindowIsKey: { false })
        let viewport = CGRect(x: 100, y: 100, width: 800, height: 600)
        var pointer = CGPoint(x: 500, y: viewport.maxY)
        fixture.controller.macPointerLocationOverride = { pointer }
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }
        var requests = 0
        fixture.controller.onHoverCaptureRequest = {
            requests += 1
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        // Along the top seam, repeatedly: nothing acquired, no entrance spent.
        for x in stride(from: 300.0, through: 700.0, by: 100.0) {
            pointer = CGPoint(x: x, y: viewport.maxY)
            #expect(!fixture.controller.updatePointerHover(
                inside: true, streamIsFrontmost: true))
        }
        #expect(requests == 0)
        #expect(sent.isEmpty)

        // Clear of it, on the same entrance, and read from where the pointer
        // actually is rather than pinned to an edge.
        pointer = CGPoint(x: 300, y: 650)
        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(requests == 1)
        #expect(sent.map(\.kind) == [.acquire])
        #expect(sent[0].x == 16_384)
        #expect(sent[0].y == 5_461)
    }

    /// The acknowledgement is not guaranteed. Caracal answers only after
    /// reading its own cursor, which fails at every lock screen and UAC
    /// prompt, and a degraded link can simply outrun the budget — but it can
    /// also have applied the acquire and lost the race to answer. Giving up
    /// has to close that generation on the wire rather than only here, or the
    /// host is left owning a cursor no release will ever arrive for.
    @Test func anUnacknowledgedAcquireIsReleasedToTheHost() async throws {
        let fixture = makeController(streamWindowIsKey: { false })
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }
        defer { fixture.controller.endGuarding() }

        fixture.controller.startCapture()
        #expect(sent.map(\.kind) == [.acquire])
        #expect(!fixture.controller.isCapturing)

        #expect(await eventually { sent.count > 1 })
        try #require(sent.map(\.kind) == [.acquire, .release])
        #expect(sent[1].generation == sent[0].generation)
        #expect(fixture.controller.cursorSync.ownership == .macOS)
        // And the pointer is still taken, on the ordinary input path.
        #expect(fixture.controller.isCapturing)
    }

    /// A hover that ends before the host answers must not cost the client its
    /// memory of where the Windows cursor is. Abandoning the acquire ran the
    /// full session reset, which forgets that position, and the next
    /// acquisition with no local pointer to read then had nothing to restore:
    /// it placed the Windows cursor at the video centre.
    @Test func anAbandonedAcquireKeepsTheHostPositionForTheNextOne() {
        let fixture = makeController(streamWindowIsKey: { false })
        let viewport = CGRect(x: 100, y: 100, width: 800, height: 600)
        var pointer = CGPoint(x: 300, y: 400)
        fixture.controller.macPointerLocationOverride = { pointer }
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        // Acquire, be acknowledged, hear one native position, then leave.
        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck, generation: 1))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 1, x: 12_000, y: 48_000))
        fixture.controller.updatePointerHover(
            inside: false, streamIsFrontmost: false)

        // A second entrance whose acquire the host never answers, ended by
        // the pointer leaving again.
        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.cursorSync.ownership
                == .placingWindows(generation: 2))
        fixture.controller.updatePointerHover(
            inside: false, streamIsFrontmost: false)

        // The host is told, rather than left owning a generation no release
        // will ever arrive for.
        #expect(sent.map(\.kind) == [.acquire, .release, .acquire, .release])
        #expect(sent[3].generation == 2)

        // Now an acquisition with no local pointer to read.
        sent.removeAll()
        pointer = CGPoint(x: -5_000, y: -5_000)
        fixture.controller.startCapture()
        #expect(sent.map(\.kind) == [.acquire])
        #expect(sent[0].x == 12_000)
        #expect(sent[0].y == 48_000)
    }

    /// A hover capture's pointer is loose, so it can be resting on the title
    /// bar when the user clicks to drag the window. That click is the window's.
    @Test func aClickInTheTitleBarBandGoesToTheWindow() {
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(
            pointerSink: pointerSink,
            streamWindowIsKey: { false })
        var pointer = CGPoint(x: 500, y: 700)
        fixture.controller.macPointerLocationOverride = { pointer }
        fixture.controller.cursorCaptureTitleBarBandProvider = {
            CGRect(x: 100, y: 772, width: 800, height: 28)
        }
        var promotions = 0
        fixture.controller.onBackgroundCapturePromotionRequest = { promotions += 1 }
        fixture.controller.onHoverCaptureRequest = {
            fixture.controller.startCaptureFromHover()
        }
        defer { fixture.controller.endGuarding() }

        fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true)
        #expect(fixture.controller.isCapturing)

        // The loose pointer walks up onto the title bar and clicks.
        pointer = CGPoint(x: 500, y: 785)
        let click = mouseEvent(.leftMouseDown, buttonNumber: 0)
        #expect(fixture.controller.handleLocalEvent(click) != nil)
        #expect(promotions == 0)
        #expect(fixture.recorder.mouse.isEmpty)
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [nil])
    }

    /// One way. The band gates acquiring, never leaving: a captured cursor
    /// still hands off at the true top of the video.
    @Test func theTitleBarBandDoesNotMoveTheHandoffEdge() throws {
        let fixture = makeController()
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.cursorCaptureTitleBarBandProvider = {
            CGRect(x: 100, y: 772, width: 800, height: 28)
        }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.02))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 1, x: 32_768, y: 0))

        // Upward through the top of the picture, which is inside the band.
        #expect(fixture.controller.releaseAtTrackedRelativeEdge(
            deltaX: 0, deltaY: -8))
        #expect(!fixture.controller.isCapturing)
        // Two points above the picture, not two above the band.
        let released = try #require(fixture.cursor.releasePoints.first ?? nil)
        #expect(released.y == viewport.maxY + 2)
        #expect(abs(released.x - viewport.midX) < 1)
    }

    @Test func hoverWaitsUntilAnExposedPartOfTheStreamIsFrontmost() {
        let fixture = makeController()
        var requests = 0
        fixture.controller.onHoverCaptureRequest = { requests += 1 }

        #expect(!fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: false))
        #expect(requests == 0)
        #expect(fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 1)
        #expect(fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 1)
    }

    @Test func ordinaryCursorModeConsumesHoverWithoutCapturing() {
        let fixture = makeController()
        var requests = 0
        fixture.controller.onHoverCaptureRequest = { requests += 1 }
        fixture.controller.setCursorSyncEnabled(false)

        #expect(fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 0)
        fixture.controller.setCursorSyncEnabled(true)
        #expect(fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 0)

        #expect(!fixture.controller.updatePointerHover(
            inside: false, streamIsFrontmost: false))
        #expect(fixture.controller.updatePointerHover(
            inside: true, streamIsFrontmost: true))
        #expect(requests == 1)
    }

    @Test func cursorHandoffConvertsAppKitGlobalCoordinatesToQuartz() {
        #expect(CursorCoordinateSpace.quartzGlobalPoint(
            fromAppKit: CGPoint(x: -20, y: 1_100),
            mainDisplayHeight: 900
        ) == CGPoint(x: -20, y: -200))
    }

    @Test func hostPositionMapsIntoAppKitViewportWithTopLeftY() {
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        #expect(CursorCoordinateSpace.appKitPoint(
            fromNormalizedTopLeft: CGPoint(x: 0.75, y: 0.25),
            in: viewport
        ) == CGPoint(x: 700, y: 650))
    }

    @Test func cursorEdgePlacesTheHiddenCursorAsPartOfRelease() {
        let fixture = makeController()
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.startCapture()
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .edge,
            edge: .right,
            generation: 1,
            x: 65_535,
            y: 0))

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [CGPoint(x: 902, y: 800)])
        fixture.controller.endGuarding()
    }

    @Test func blockedHostEdgeImmediatelyReacquiresOwnership() {
        let fixture = makeController()
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        var probed: [(CursorSyncEdge, CGPoint)] = []
        fixture.controller.cursorEdgeHandoffAllowed = { edge, point in
            probed.append((edge, point))
            return false
        }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .edge,
            edge: .right,
            generation: 1,
            x: 65_535,
            y: 16_384))

        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.cursorSync.ownership == .placingWindows(generation: 2))
        #expect(fixture.cursor.releasePoints.isEmpty)
        #expect(probed.count == 1)
        #expect(probed.first?.0 == .right)
        #expect(probed.first?.1 == CGPoint(
            x: 902,
            y: viewport.maxY - viewport.height * CGFloat(16_384) / 65_535))
    }

    @Test func blockedHostEdgeReplaysMotionWithoutASecondPositionSeed() {
        let sink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: sink)
        let viewport = CGRect(x: -20_000, y: -20_000,
                              width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.cursorEdgeHandoffAllowed = { _, _ in false }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }

        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }

        // Put Moonlight's normalized virtual cursor on the bottom edge before
        // Caracal reports the corresponding host edge.
        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 0,
            deltaY: 300))
        let eventsBeforeReacquire = sink.events

        // Caracal samples at 60 Hz, so by the time its edge report lands the
        // client has usually moved on. This x is a quarter of the desktop away
        // from where the client actually has the cursor, which is the shape of
        // a real stale report rather than its size.
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .edge,
            edge: .bottom,
            generation: 1,
            x: 16_384,
            y: 65_535))
        #expect(fixture.controller.cursorSync.ownership
                == .placingWindows(generation: 2))
        // The reacquire carries the client's own position, not the stale one.
        // The host places the Windows cursor at whatever this packet says, so
        // sending the stale point back is what moved the cursor and made the
        // next delta drag it home again.
        #expect(sent.last?.kind == .acquire)
        #expect(sent.last?.x == 32_768)

        // This movement leaves the edge while the reliable acquire round trip
        // is open. It must not escape as ordinary relative motion.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 20, deltaY: -60)) == nil)
        #expect(sink.events == eventsBeforeReacquire)

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 2,
            x: 32_768,
            y: 65_535))

        #expect(fixture.controller.cursorSync.ownership
                == .windows(generation: 2))
        #expect(sent.map(\.kind) == [.acquire, .acquire])
        #expect(sink.events.filter {
            if case .absolutePosition = $0 { return true }
            return false
        }.count == 1)
        #expect(!sink.events.contains {
            if case .relativeMotion = $0 { return true }
            return false
        })
        #expect(sink.events.last == .relativeMotionAsPosition(
            RelativePointerDelta(x: 819, y: -3_276)))
        #expect(abs((fixture.controller.cursorSync.clientCursorPosition?.x ?? 0)
                    - (0.5 + 20.0 / 800.0)) < 0.000_001)
        #expect(abs((fixture.controller.cursorSync.clientCursorPosition?.y ?? 0)
                    - 0.9) < 0.000_001)
    }

    @Test func negotiatedFullscreenPassageStillHandsOff() {
        let fixture = makeController()
        let viewport = CGRect(x: 0, y: 0, width: 800, height: 600)
        let layoutGate = CursorEdgeAlignmentGate(
            sourceFrame: viewport,
            displayFrames: [
                viewport,
                CGRect(x: 200, y: 600, width: 400, height: 500)
            ])
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.cursorEdgeHandoffAllowed = { edge, point in
            layoutGate.allows(edge, atAppKitScreenPoint: point)
        }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }

        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .edge,
            edge: .top,
            generation: 1,
            x: 32_768,
            y: 0))

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.controller.cursorSync.ownership == .macOS)
        // The host edge already closed ownership. No compensating acquire is
        // sent for a point inside the negotiated path to the upper display.
        #expect(sent.map(\.kind) == [.acquire])
        #expect(abs((fixture.cursor.releasePoints.last??.x ?? 0)
                    - CGFloat(32_768) / 65_535 * viewport.width) < 0.001)
        #expect(fixture.cursor.releasePoints.last??.y == 602)
    }

    @Test func hostDisabledAcknowledgementFallsBackToOrdinaryCapture() {
        let fixture = makeController()
        // A viewport around the pointer, so the acquire has a local point to
        // read. Built from the pinned pointer rather than the live one: sampling
        // `NSEvent.mouseLocation` here and letting the controller sample it
        // again a few lines later asks the user's hand to hold still in between.
        let pointer = idlePointer
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: pointer.x - 400, y: pointer.y - 300, width: 800, height: 600)
        }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }

        fixture.controller.startCapture()
        #expect(!fixture.controller.isCapturing)
        #expect(sent.map(\.kind) == [.acquire])

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.hostDisabled,
            generation: 1))

        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.cursorSync.ownership == .macOS)
        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true)
        ])
        fixture.controller.endGuarding()
    }

    @Test func absoluteEdgeUsesAssociatedLocalCursorInsteadOfHostSample() {
        let fixture = makeController()
        fixture.controller.pointerConfiguration = PointerInputConfiguration(pointerMode: .absolute)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 100, y: 200, width: 800, height: 600)
        }
        fixture.controller.startCapture()
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .edge,
            edge: .bottom,
            generation: 1,
            x: 0,
            y: 65_535))

        #expect(fixture.cursor.releasePoints == [nil])
        fixture.controller.endGuarding()
    }

    @Test func releaseChordTogglesCaptureAndIsSwallowed() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        let release = keyEvent(.keyDown, keyCode: 0x20, flags: .command)
        #expect(fixture.controller.handleLocalEvent(release) == nil)
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.controller.handleLocalEvent(release) == nil)
        #expect(fixture.controller.isCapturing)
        // Never reaches the host, and never types its own letter.
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func relativeReleaseUsesTheLatestOwnedHostPosition() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 803, y: 585))
        let fixture = makeController(cursorTarget: target)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(
            atTopLeft: CGPoint(x: 0.13, y: 0.69))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 28_555,
            y: 24_551))

        let release = keyEvent(.keyDown, keyCode: 0x20, flags: .command)
        #expect(fixture.controller.handleLocalEvent(release) == nil)

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [target.appKitScreenPoint])
    }

    @Test func relativeOutwardMotionAtAReportedEdgeReleasesImmediately() {
        let fixture = makeController()
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(
            atTopLeft: CGPoint(x: 0.25, y: 0.25))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 16_384))

        #expect(fixture.controller.releaseAtTrackedRelativeEdge(
            deltaX: -3, deltaY: 0))

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [CGPoint(
            x: 98,
            y: viewport.maxY - viewport.height * CGFloat(16_384) / 65_535)])
    }

    @Test func visibleDesktopMotionUsesTheNormalizedVirtualCursor() {
        let sink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: sink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }

        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true)
        ])

        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 200,
            deltaY: -150))
        #expect(fixture.controller.cursorSync.clientCursorPosition == CGPoint(
            x: 0.75,
            y: 0.25))
        #expect(sink.events == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: 0.5,
                normalizedTopLeftY: 0.5)!),
            .relativeMotionAsPosition(RelativePointerDelta(
                x: 8_191,
                y: -8_191))
        ])
    }

    @Test func oneLargeDesktopMotionCrossesWithoutAHostEdgeSample() {
        let sink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: sink)
        let viewport = CGRect(x: -20_000, y: -20_000,
                              width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }

        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 401,
            deltaY: 0))

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [CGPoint(x: -19_198, y: -19_700)])
        // Only the acquisition seed was sent. The crossing delta never reaches
        // Windows as a clamped position first.
        #expect(sink.events.count == 1)
    }

    @Test func desktopEdgeHandoffWarpsTheHiddenCursorToTheSeam() {
        let sink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: sink)
        let viewport = CGRect(x: -20_000, y: -20_000,
                              width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }

        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 600,
            deltaY: 0))

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [CGPoint(x: -19_198, y: -19_700)])
        #expect(sink.events.count == 1)
    }

    @Test func buttonHoldBlocksPredictedDesktopEdgeHandoff() {
        let sink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: sink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }

        #expect(fixture.cursor.captures.last?.association == .disassociated)

        #expect(fixture.controller.handleLocalEvent(
            mouseEvent(.leftMouseDown, buttonNumber: 0)) == nil)
        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 401,
            deltaY: 0))

        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.cursorSync.clientCursorPosition == CGPoint(
            x: 1,
            y: 0.5))
        #expect(fixture.cursor.releasePoints.isEmpty)
        #expect(sink.events.count == 2)

        #expect(fixture.controller.handleLocalEvent(
            mouseEvent(.leftMouseUp, buttonNumber: 0)) == nil)
    }

    @Test func hiddenCursorKeepsUnmodifiedRelativeGameInput() {
        let sink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: sink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }

        #expect(fixture.cursor.captures.last?.association == .disassociated)

        #expect(!fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 7,
            deltaY: -3))
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 7, deltaY: -3)) == nil)
        #expect(sink.events == [
            .relativeMotion(RelativePointerDelta(x: 7, y: -3))
        ])
    }

    @Test func returningToDesktopReseedsBeforeNormalizedMotion() {
        let sink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: sink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 20_000,
            y: 20_000))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 49_151,
            y: 16_384))
        defer { fixture.controller.endGuarding() }

        #expect(fixture.cursor.captures.map(\.association) == [
            .disassociated,
            .disassociated
        ])

        #expect(sink.events == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: CGFloat(49_151) / 65_535,
                normalizedTopLeftY: CGFloat(16_384) / 65_535)!)
        ])
        #expect(fixture.controller.handleCursorSynchronizedRelativeMotion(
            deltaX: 80,
            deltaY: 0))
        #expect(sink.events.last == .relativeMotionAsPosition(
            RelativePointerDelta(x: 3_276, y: 0)))
    }

    @Test func relativeInwardMotionAtAReportedEdgeStaysCaptured() {
        let fixture = makeController()
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 100, y: 200, width: 800, height: 600)
        }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(
            atTopLeft: CGPoint(x: 0.25, y: 0.25))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 16_384))

        #expect(!fixture.controller.releaseAtTrackedRelativeEdge(
            deltaX: 3, deltaY: 0))

        #expect(fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints.isEmpty)
    }

    @Test func relativeOutwardMotionStaysCapturedAtABlockedDisplayEdge() {
        let fixture = makeController()
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 100, y: 200, width: 800, height: 600)
        }
        fixture.controller.cursorEdgeHandoffAllowed = { _, _ in false }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(
            atTopLeft: CGPoint(x: 0.25, y: 0.25))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            sequence: 1,
            x: 0,
            y: 16_384))

        #expect(!fixture.controller.releaseAtTrackedRelativeEdge(
            deltaX: -3, deltaY: 0))
        #expect(fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints.isEmpty)
    }

    @Test func absoluteMotionUsesTheSameDisplayEdgeGate() {
        let fixture = makeController()
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .absolute)
        fixture.controller.cursorEdgeHandoffAllowed = { edge, _ in edge == .right }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(
            atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        #expect(!fixture.controller.releaseAtLocalAbsoluteEdge(
            at: CGPoint(x: 400, y: 801), viewport: viewport))
        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.releaseAtLocalAbsoluteEdge(
            at: CGPoint(x: 901, y: 500), viewport: viewport))
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [nil])
    }

    @Test func hostCursorEnteringACoveredPartReleasesAtItsMappedPoint() {
        let fixture = makeController()
        let viewport = CGRect(x: 100, y: 200, width: 800, height: 600)
        fixture.controller.cursorCaptureViewportProvider = { viewport }
        var probedPoints: [CGPoint] = []
        fixture.controller.cursorOcclusionProbeOverride = { point in
            probedPoints.append(point)
            return true
        }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        uptime += 2
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 16_384,
            y: 32_768))

        let expected = CursorCoordinateSpace.appKitPoint(
            fromNormalizedTopLeft: CGPoint(
                x: CGFloat(16_384) / 65_535,
                y: CGFloat(32_768) / 65_535),
            in: viewport)
        #expect(probedPoints == [expected])
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [expected])
    }

    /// The occlusion probe is a synchronous round trip to the window server,
    /// and the host reports its cursor at 60 Hz. Asking on every report put
    /// sixty blocking calls a second on the main thread, behind the same
    /// WindowServer that is compositing the stream, and a spindump caught the
    /// main thread parked in one of them. Stalls of seconds followed, and mouse
    /// events cannot be delivered while the main thread is blocked.
    @Test func theOcclusionProbeIsRateLimitedNotAskedPerPacket() {
        let fixture = makeController()
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 100, y: 200, width: 800, height: 600)
        }
        var probes = 0
        fixture.controller.cursorOcclusionProbeOverride = { _ in
            probes += 1
            return false
        }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        uptime += 2
        // A second of host reports, delivered far faster than a second.
        for sequence in 1...60 {
            fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
                kind: .position,
                generation: 1,
                sequence: UInt32(sequence),
                x: UInt32(16_384 + sequence),
                y: 32_768))
        }

        // One ask, not sixty. The rest reuse the negative answer.
        #expect(probes == 1)
        #expect(fixture.controller.isCapturing)
    }

    /// The positive answer is deliberately not cached: it releases the cursor,
    /// and a stale yes would hand the pointer back for a point the cursor had
    /// already left.
    @Test func aCoveredCursorIsStillReleasedOnTheFirstReport() {
        let fixture = makeController()
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 100, y: 200, width: 800, height: 600)
        }
        var probes = 0
        fixture.controller.cursorOcclusionProbeOverride = { _ in
            probes += 1
            return true
        }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        uptime += 2
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 1, x: 16_384, y: 32_768))

        #expect(probes == 1)
        #expect(!fixture.controller.isCapturing)
    }

    /// Command-Tabbing back into a fullscreen stream re-engages capture about
    /// 45 ms after activation, and the first 60 Hz host report lands within
    /// 17 ms of that, while the app switcher's dismissal panel is still fading
    /// over the video. Its window used to answer the probe, so the fresh
    /// capture released itself before the user's first input arrived: 37 of
    /// 149 returns in one session log, each needing a click to re-lock. A
    /// window really covering the video is still there when the holdoff opens.
    @Test func aFreshCaptureOutwaitsTheAppSwitcherBeforeOcclusionReleases() {
        let fixture = makeController()
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 100, y: 200, width: 800, height: 600)
        }
        var probes = 0
        fixture.controller.cursorOcclusionProbeOverride = { _ in
            probes += 1
            return true
        }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        // Reports arriving while the switcher is mid-dismissal. Nothing asks
        // the window server, and the capture holds.
        for sequence in 1...3 {
            uptime += 0.1
            fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
                kind: .position, generation: 1, sequence: UInt32(sequence),
                x: 16_384, y: 32_768))
        }
        #expect(probes == 0)
        #expect(fixture.controller.isCapturing)

        // Past the holdoff, the first report probes, and a window still
        // covering the point releases as it always did.
        uptime += 1
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position, generation: 1, sequence: 4, x: 16_384, y: 32_768))
        #expect(probes == 1)
        #expect(!fixture.controller.isCapturing)
    }

    @Test func hostCursorOverTheFrontmostStreamWindowStaysCaptured() {
        let fixture = makeController()
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: 100, y: 200, width: 800, height: 600)
        }
        fixture.controller.cursorOcclusionProbeOverride = { _ in false }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        uptime += 2
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 16_384,
            y: 32_768))

        #expect(fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints.isEmpty)
    }

    @Test func absoluteOcclusionReleaseKeepsTheAssociatedMacPosition() {
        let fixture = makeController()
        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .absolute)
        let mac = idlePointer
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: mac.x - 200, y: mac.y - 100, width: 400, height: 200)
        }
        fixture.controller.cursorOcclusionProbeOverride = { _ in true }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(atTopLeft: CGPoint(x: 0.5, y: 0.5))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))

        uptime += 2
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 32_768,
            y: 32_768))

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [nil])
    }

    @Test func absoluteReleaseKeepsTheAssociatedLocalCursorPosition() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 803, y: 585))
        let fixture = makeController(cursorTarget: target)
        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .absolute)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }
        fixture.controller.cursorSync.beginWindows(
            atTopLeft: CGPoint(x: 0.13, y: 0.69))
        #expect(fixture.controller.cursorSync.acknowledgeWindows(generation: 1))
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            generation: 1,
            sequence: 1,
            x: 28_555,
            y: 24_551))

        let release = keyEvent(.keyDown, keyCode: 0x20, flags: .command)
        #expect(fixture.controller.handleLocalEvent(release) == nil)

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.releasePoints == [nil])
    }

    @Test func ordinaryKeyboardRecaptureDoesNotWarpAnOutsideCursor() {
        let fixture = makeController()
        fixture.controller.setCursorSyncEnabled(false)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        let release = keyEvent(.keyDown, keyCode: 0x20, flags: .command)
        #expect(fixture.controller.handleLocalEvent(release) == nil)
        #expect(!fixture.controller.isCapturing)
        #expect(fixture.controller.handleLocalEvent(release) == nil)

        #expect(!fixture.controller.isCapturing)
        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true)
        ])
    }

    @Test func releaseChordUsesKnownHostPositionWhenRecapturing() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 500, y: 400))
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(cursorTarget: target,
                                     pointerSink: pointerSink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }
        // The first capture is only setup for this keyboard-recapture test.
        // Ask for ordinary capture explicitly instead of relying on the old
        // bug where an outside pointer silently bypassed Cursor Sync.
        fixture.controller.setCursorSyncEnabled(false)
        fixture.controller.startCapture()
        fixture.controller.setCursorSyncEnabled(true)
        defer { fixture.controller.endGuarding() }

        let release = keyEvent(.keyDown, keyCode: 0x20, flags: .command)
        #expect(fixture.controller.handleLocalEvent(release) == nil)
        #expect(!fixture.controller.isCapturing)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            sequence: 1,
            x: 49_151,
            y: 16_384))
        #expect(fixture.controller.handleLocalEvent(release) == nil)

        #expect(!fixture.controller.isCapturing)
        #expect(sent.map(\.kind) == [.acquire])
        #expect(sent.first?.x == 49_151)
        #expect(sent.first?.y == 16_384)
        #expect(pointerSink.events.isEmpty)

        fixture.cursor.relativeMotionRebase = RelativeMotionRebase(
            deltaX: 69, deltaY: -377)
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1))
        #expect(fixture.controller.isCapturing)
        #expect(fixture.controller.activePointerMode == .relative)
        #expect(pointerSink.events == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: Double(49_151) / 65_535,
                normalizedTopLeftY: Double(16_384) / 65_535)!)
        ])
        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true),
            CursorCaptureRecord(association: .disassociated,
                                target: target,
                                tracksRelativeMotion: true)
        ])

        // WindowServer carries the hidden cursor warp in the first nonzero
        // relative event. Only that known component is removed; physical
        // movement bundled into the event still advances the normalized
        // desktop cursor.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 0, deltaY: 0)) == nil)
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 74, deltaY: -381)) == nil)
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 2, deltaY: 3)) == nil)
        #expect(pointerSink.events == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: Double(49_151) / 65_535,
                normalizedTopLeftY: Double(16_384) / 65_535)!),
            .relativeMotionAsPosition(RelativePointerDelta(x: 204, y: -218)),
            .relativeMotionAsPosition(RelativePointerDelta(x: 82, y: 163))
        ])
    }

    /// A debt is only claimed by a sample that plausibly carries the warp.
    ///
    /// WindowServer does not always fold the parking warp into the next event,
    /// and subtracting it from whatever arrived turned one-count jitter into a
    /// warp-sized jump the other way. The tapes caught
    /// `raw=(-1,0) debt=(-464,-16) forwarded=(+463,+16)`.
    @Test func aRebaseIsNotClaimedByASampleThatCannotContainIt() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 500, y: 400))
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(cursorTarget: target,
                                     pointerSink: pointerSink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        fixture.cursor.relativeMotionRebase = RelativeMotionRebase(
            deltaX: -464, deltaY: -16)
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }
        #expect(fixture.controller.isCapturing)

        // The jitter sample that used to be handed the whole debt. It travels
        // one point, so it forwards one point.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -1, deltaY: 0)) == nil)
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: -1, y: 0))
        ])

        // The debt is still armed, and the event that does carry it still has it
        // removed: the warp is cancelled, the movement bundled with it is not.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -470, deltaY: -18)) == nil)
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: -1, y: 0)),
            .relativeMotion(RelativePointerDelta(x: -6, y: -2))
        ])
    }

    /// And a sample that is not carrying it retires it, so it cannot corrupt an
    /// unrelated movement seconds later. The tapes caught debts of 291 and 799
    /// points claimed ten seconds after they were armed.
    ///
    /// The movement below is unrelated in the only sense that matters here: it
    /// does not point along the warp. This test used to move (810, 90) against
    /// a debt of (799, 83), which is collinear with it and slightly longer, so
    /// it was not describing an unrelated movement at all. It was describing
    /// the exact shape of a real carry, a warp plus a small movement bundled
    /// into one event, and asserting the debt be dropped from it. See
    /// ``aRebaseIsStillClaimedByTheEventThatCarriesItAfterAPause``.
    @Test func aRebaseNobodyClaimedExpiresInsteadOfWaiting() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 500, y: 400))
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(cursorTarget: target,
                                     pointerSink: pointerSink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.cursor.relativeMotionRebase = RelativeMotionRebase(
            deltaX: 799, deltaY: 83)
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }
        #expect(fixture.controller.isCapturing)

        uptime += 10
        // Ten seconds later, and across the warp rather than along it. This
        // movement really is a movement, and it goes to the host whole.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 60, deltaY: -200)) == nil)
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: 60, y: -200))
        ])

        // And it is gone, so the movement after it is untouched too.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: 810, deltaY: 90)) == nil)
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: 60, y: -200)),
            .relativeMotion(RelativePointerDelta(x: 810, y: 90))
        ])
    }

    /// Letting go of a Windows title bar, and the pause before the next nudge.
    ///
    /// Windows' modal move loop clips the cursor, so the transport leaves
    /// normalized desktop motion for the length of the drag and comes back when
    /// the clip does. Coming back re-parks the hidden Mac cursor at the mapped
    /// host point, which arms a debt the size of the whole drag. Nothing moves
    /// yet: the absolute resync that goes out with it puts Windows exactly
    /// where it already is.
    ///
    /// WindowServer then folds that warp into the next physical event, whenever
    /// it arrives, and a person letting go of a title bar and then nudging the
    /// mouse takes far longer over it than any event bucket. Retiring the debt
    /// on age before asking whether this sample carried it forwarded the warp
    /// whole. From a session tape: `relative-rebase expired debt=(-123.9,29.6)`
    /// on an 855 by 556 viewport, and the host cursor moved -9654 and +3428 of
    /// 65535 on a two-point movement, which is that debt and nothing else.
    ///
    /// The debt is subtracted above the transport branch, so this asserts the
    /// arithmetic through the ordinary relative packet; the tape's own case was
    /// carrying it through the normalized one.
    @Test func aRebaseIsStillClaimedByTheEventThatCarriesItAfterAPause() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 500, y: 400))
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(cursorTarget: target,
                                     pointerSink: pointerSink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        fixture.cursor.relativeMotionRebase = RelativeMotionRebase(
            deltaX: -124, deltaY: 30)
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 32_768,
            y: 32_768))
        defer { fixture.controller.endGuarding() }
        #expect(fixture.controller.isCapturing)

        // Three seconds of nobody touching the mouse, then two points of nudge
        // with the parking warp folded into the same event.
        uptime += 3
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -126, deltaY: 29)) == nil)
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: -2, y: -1))
        ])

        // Claimed once. The movement after it carries no warp and keeps all of
        // itself.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -126, deltaY: 29)) == nil)
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: -2, y: -1)),
            .relativeMotion(RelativePointerDelta(x: -126, y: 29))
        ])
    }

    /// The seam case, and the reason claiming the debt is safer than dropping
    /// it rather than more dangerous.
    ///
    /// A parking warp usually points wherever the drag went, so it is often
    /// aimed straight out through a display edge. When the host cursor is
    /// pinned against that edge, an unclaimed debt is not just a jump: it is a
    /// large outward delta arriving at a pinned edge, which is the exact
    /// signature ``StreamInputController/releaseAtTrackedRelativeEdge(deltaX:deltaY:)``
    /// reads as "the user is taking the cursor to the other monitor". The hand
    /// below is moving two points *into* the video while the raw event reads
    /// 122 points out of it. Subtracting the warp is what tells those apart.
    @Test func aWarpPointingOutThroughTheSeamDoesNotHandTheCursorOff() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 500, y: 400))
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(cursorTarget: target,
                                     pointerSink: pointerSink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        var uptime: TimeInterval = 1_000
        fixture.controller.uptimeOverride = { uptime }
        // Aimed left, and the host cursor below is pinned against the left edge.
        fixture.cursor.relativeMotionRebase = RelativeMotionRebase(
            deltaX: -124, deltaY: 30)
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 0,
            y: 32_768))
        defer { fixture.controller.endGuarding() }
        #expect(fixture.controller.isCapturing)
        let releasesBefore = fixture.cursor.releases

        uptime += 3
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -122, deltaY: 30)) == nil)
        // Two points back into the video, so nothing crossed anything.
        #expect(pointerSink.events == [
            .relativeMotion(RelativePointerDelta(x: 2, y: 0))
        ])
        #expect(fixture.cursor.releases == releasesBefore)
        #expect(fixture.controller.isCapturing)
    }

    /// And the guard that has always stopped a drag at the seam is still the
    /// button, not the debt: a held button keeps the pointer in the stream even
    /// when the sample really is a large outward movement at a pinned edge.
    @Test func aDragTowardTheSeamKeepsThePointerInTheStream() {
        let target = CursorCaptureTarget(
            appKitScreenPoint: CGPoint(x: 500, y: 400))
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(cursorTarget: target,
                                     pointerSink: pointerSink)
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: -20_000, y: -20_000, width: 800, height: 600)
        }
        fixture.controller.cursorSyncPacketSender = { _ in }
        var buttons = 0
        fixture.controller.pressedMouseButtonsOverride = { buttons }
        fixture.controller.startCapture()
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            flags: CursorSyncFlags.cursorHidden,
            generation: 1,
            x: 0,
            y: 32_768))
        defer { fixture.controller.endGuarding() }
        let releasesBefore = fixture.cursor.releases

        buttons = 1
        // Straight out through the pinned left edge, and a long way.
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 0)) == nil)
        #expect(fixture.cursor.releases == releasesBefore)
        #expect(fixture.controller.isCapturing)

        // Nothing here published a new policy, so the router still has the
        // left edge in its word and does raise the crossing. That is the point:
        // production republishes on the button event, and underneath that the
        // main-actor guard in `completeEdgeCrossing` refuses it anyway, which
        // is what the assertion above just exercised. The published half is
        // `aMouseButtonEmptiesThePublishedEdgesAndPuttingItBackRestoresThem`.
        #expect(fixture.controller.motionRouter.policy.hostEdges == [.left])

        // Let go, and the same movement hands the pointer over.
        buttons = 0
        #expect(fixture.controller.handleLocalEvent(
            mouseMovedEvent(deltaX: -400, deltaY: 0)) == nil)
        #expect(fixture.cursor.releases == releasesBefore + 1)
        #expect(!fixture.controller.isCapturing)
    }

    @Test func keyboardRecaptureUsesTheMovedMacCursorWhenItIsInsideVideo() {
        let pointerSink = RecordingPointerEventSink()
        let fixture = makeController(pointerSink: pointerSink)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        let release = keyEvent(.keyDown, keyCode: 0x20, flags: .command)
        #expect(fixture.controller.handleLocalEvent(release) == nil)
        #expect(!fixture.controller.isCapturing)

        // Windows still reports its old point, but the released Mac cursor has
        // since moved to the centre of the streamed viewport.
        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .position,
            sequence: 1,
            x: 6_554,
            y: 13_107))
        let mac = idlePointer
        fixture.controller.cursorCaptureViewportProvider = {
            CGRect(x: mac.x - 200, y: mac.y - 100,
                   width: 400, height: 200)
        }
        var sent: [CursorSyncPacket] = []
        fixture.controller.cursorSyncPacketSender = { sent.append($0) }

        #expect(fixture.controller.handleLocalEvent(release) == nil)
        #expect(sent.map(\.kind) == [.acquire])
        #expect(sent.first?.x == 32_768)
        #expect(sent.first?.y == 32_768)

        fixture.controller.receiveCursorSyncPacket(CursorSyncPacket(
            kind: .acquireAck,
            generation: 1))

        #expect(fixture.controller.isCapturing)
        #expect(pointerSink.events == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: 0.5,
                normalizedTopLeftY: 0.5)!)
        ])
        #expect(fixture.cursor.captures == [
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true),
            CursorCaptureRecord(association: .disassociated,
                                target: nil,
                                tracksRelativeMotion: true)
        ])
    }

    @Test func releaseChordRepeatsAndKeyUpAreSwallowedToo() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x20, flags: .command))
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x20, flags: .command, repeat: true)) == nil)
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x20, flags: .command)) == nil)
        // One toggle, not three.
        #expect(!fixture.controller.isCapturing)
    }

    @Test func rebindingTheReleaseChordMovesIt() {
        let fixture = makeController()
        fixture.controller.bindings[.releaseCapture] = KeyChord(macKeyCode: 0x06,
                                                                modifiers: [.control, .option, .shift])
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // The old chord is now an ordinary key and goes to the host.
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x20, flags: .command))
        #expect(fixture.controller.isCapturing)
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x55])

        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x06, flags: [.control, .option, .shift]))
        #expect(!fixture.controller.isCapturing)
    }

    @Test func chordsMatchTheirExactModifiers() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // Shift-Command-U is not Command-U, so it goes to the host the way any
        // other key does.
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x20, flags: [.command, .shift]))
        #expect(fixture.controller.isCapturing)
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x55])
    }

    @Test func capsLockAndFunctionDoNotBreakAChord() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x20, flags: [.command, .capsLock, .function]))
        #expect(!fixture.controller.isCapturing)
    }

    @Test func aHeldChordReleasesRemoteInputWithoutReleasingTheCursor() {
        let fixture = makeController()
        var reported: [(InputActionID, UInt16)] = []
        fixture.controller.isStreamingProvider = { true }
        fixture.controller.onHeldAction = { reported.append(($0, $1)) }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // Something is down on the host when the chord arrives, and the hold
        // holds the event queue shut, so its release is never coming through
        // this monitor. It has to be sent now or the host keeps the key.
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x00))
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x0D, flags: .command)) == nil)

        // The key code travels with the report because the app waits that key
        // out against the window server rather than against events.
        #expect(reported.map(\.0) == [.stopStream])
        #expect(reported.map(\.1) == [0x0D])
        #expect(fixture.controller.isCapturing)
        #expect(fixture.cursor.releases == 0)
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func theAutoRepeatOfAHeldChordIsSwallowedRatherThanReported() {
        // The app blocks on the hold from inside the monitor callback, so a
        // repeat that got through would start a second hold on top of the
        // first. This is the leak that quit the app behind Serval: every repeat
        // used to re-enter the hold and report the chord released.
        let fixture = makeController()
        var reported: [(InputActionID, UInt16)] = []
        fixture.controller.isStreamingProvider = { true }
        fixture.controller.onHeldAction = { reported.append(($0, $1)) }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x0C, flags: .command))
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x0C, flags: .command, repeat: true)) == nil)

        #expect(reported.map(\.0) == [.quitApp])
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func heldActionsDoNothingWhenNoStreamIsRunning() {
        let fixture = makeController()
        var reported: [(InputActionID, UInt16)] = []
        fixture.controller.isStreamingProvider = { false }
        fixture.controller.onHeldAction = { reported.append(($0, $1)) }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x0C, flags: .command))
        #expect(reported.isEmpty)
    }

    @Test func globeFTogglesDedicatedFullscreenOnceAndIsSwallowed() {
        let fixture = makeController()
        var toggles = 0
        fixture.controller.onFullscreenToggle = { toggles += 1 }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x03, flags: .function)) == nil)
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x03, flags: .function, repeat: true)) == nil)
        // Globe was released first, so F's key-up no longer carries .function.
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x03)) == nil)
        #expect(toggles == 1)
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func controlCommandFGoesToTheHostLikeAnyOtherChord() {
        // It stopped being the macOS fullscreen shortcut before the version
        // Serval targets, so holding it back only took a chord away from
        // Windows to protect something the system no longer uses.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        let classic = keyEvent(.keyDown, keyCode: 0x03, flags: [.control, .command])
        #expect(fixture.controller.handleLocalEvent(classic) == nil)
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x46])
    }

    @Test func escapeIsSwallowedWhenReleasedAndSentWhenCaptured() {
        let fixture = makeController()
        fixture.controller.beginGuarding()
        defer { fixture.controller.endGuarding() }

        // Released: AppKit would read it as cancel and leave fullscreen.
        #expect(fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x35)) == nil)
        #expect(fixture.recorder.keyboard.isEmpty)

        fixture.controller.startCapture()
        #expect(fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x35)) == nil)
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x1B])
    }

    @Test func commandAloneSendsNothingWhenTheStartMenuIsSuppressed() {
        let fixture = makeController()
        fixture.controller.suppressesStartMenu = true
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // Command down, Command up, nothing in between. Windows opens the Start
        // menu on exactly this, so the host must not see it at all.
        _ = fixture.controller.handleLocalEvent(keyEvent(.flagsChanged, keyCode: 0x37, flags: .command))
        _ = fixture.controller.handleLocalEvent(keyEvent(.flagsChanged, keyCode: 0x37, flags: []))
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func winChordsStillWorkWhenTheStartMenuIsSuppressed() {
        let fixture = makeController()
        fixture.controller.suppressesStartMenu = true
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // Command-E, the Windows shortcut for File Explorer. The held-back
        // Windows key has to arrive before the key it modifies.
        _ = fixture.controller.handleLocalEvent(keyEvent(.flagsChanged, keyCode: 0x37, flags: .command))
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x0E, flags: .command))
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyUp, keyCode: 0x0E, flags: .command))
        _ = fixture.controller.handleLocalEvent(keyEvent(.flagsChanged, keyCode: 0x37, flags: []))

        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x5B, 0x45, 0x45, 0x5B])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func releasingCaptureDoesNotSendAWindowsKeyThatNeverWentDown() {
        // A stray Windows key-up with no down is exactly what opens the Start
        // menu, so the teardown path has to know the press was held back.
        let fixture = makeController()
        fixture.controller.suppressesStartMenu = true
        fixture.controller.startCapture()

        _ = fixture.controller.handleLocalEvent(keyEvent(.flagsChanged, keyCode: 0x37, flags: .command))
        fixture.controller.stopCapture()
        fixture.controller.endGuarding()
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func releasingCaptureWithOptionHeldMasksTheAltRelease() {
        // Alt went down with Option. Released with nothing since, it would
        // read as a bare tap and focus the Windows menu bar.
        let fixture = makeController()
        fixture.controller.startCapture()

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        fixture.controller.stopCapture()
        fixture.controller.endGuarding()

        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA4, 0xE8, 0xE8, 0xA4])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func releasingCaptureReleasesEveryOrdinaryKeyStillDown() {
        let fixture = makeController()
        fixture.controller.startCapture()

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x00)) // A
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x0B)) // B
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyUp, keyCode: 0x00))
        fixture.controller.stopCapture()
        fixture.controller.endGuarding()

        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x41, 0x42, 0x41, 0x42])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func releasingCaptureReleasesEveryMouseButtonStillDown() {
        let fixture = makeController()
        fixture.controller.startCapture()

        _ = fixture.controller.handleLocalEvent(mouseEvent(.leftMouseDown, buttonNumber: 0))
        fixture.controller.stopCapture()
        fixture.controller.endGuarding()

        #expect(fixture.recorder.mouse == [
            MouseRecord(action: CChar(BUTTON_ACTION_PRESS), button: BUTTON_LEFT),
            MouseRecord(action: CChar(BUTTON_ACTION_RELEASE), button: BUTTON_LEFT)
        ])
    }

    @Test func commandQAndCommandWMenuHoldsKeepTheCursorCaptured() {
        // AppKit matches these as menu key equivalents, so the monitor never
        // sees them and the host may still be holding earlier input. Clear that
        // remote state without giving macOS the cursor during either hold.
        let fixture = makeController()
        var reported: [(InputActionID, UInt16)] = []
        fixture.controller.isStreamingProvider = { true }
        fixture.controller.onHeldAction = { reported.append(($0, $1)) }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x00))
        fixture.controller.beginHeldActionFromMenu(.quitApp, macKeyCode: 0x0C)
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x0B))
        fixture.controller.beginHeldActionFromMenu(.stopStream, macKeyCode: 0x0D)

        #expect(fixture.controller.isCapturing)
        #expect(fixture.cursor.releases == 0)
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP),
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)
        ])
        #expect(reported.map(\.0) == [.quitApp, .stopStream])
        #expect(reported.map(\.1) == [0x0C, 0x0D])
    }

    @Test func globeF11GoesToWindowsWhenCaptured() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(
            keyEvent(.flagsChanged, keyCode: 0x3F, flags: .function))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x67, flags: .function))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x67, flags: .function))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.flagsChanged, keyCode: 0x3F, flags: []))

        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x7A, 0x7A])
        #expect(fixture.shortcuts.engagements == 1)
        #expect(fixture.shortcuts.releases == 1)
    }

    @Test func bareFunctionRowActionsStayWithMacOS() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // F1/F2 are brightness and F3 is Mission Control on the Apple row.
        for keyCode: UInt16 in [0x7A, 0x78, 0x63] {
            let event = keyEvent(.keyDown, keyCode: keyCode)
            #expect(fixture.controller.handleLocalEvent(event) === event)
        }

        #expect(fixture.recorder.keyboard.isEmpty)
        #expect(fixture.shortcuts.engagements == 0)
    }

    @Test func controlArrowsGoToWindowsWhenCaptured() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(
            keyEvent(.flagsChanged, keyCode: 0x3B, flags: .control))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7B, flags: .control))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x7B, flags: .control))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7C, flags: .control))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x7C, flags: .control))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.flagsChanged, keyCode: 0x3B, flags: []))

        #expect(fixture.recorder.keyboard.map(\.keyCode) == [
            0xA2, 0x25, 0x25, 0x27, 0x27, 0xA2
        ])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP),
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
        ])
        #expect(fixture.shortcuts.engagements == 1)
        #expect(fixture.shortcuts.releases == 1)
    }

    @Test func commandTabReleasesWindowsAndReturnsToMacOS() {
        let fixture = makeController()
        fixture.controller.startCapture()

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x00))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.flagsChanged, keyCode: 0x37, flags: .command))
        let tab = keyEvent(.keyDown, keyCode: 0x30, flags: .command)
        #expect(fixture.controller.handleLocalEvent(tab) === tab)

        #expect(!fixture.controller.isCapturing)
        #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0x09))
        // The pending Command never reaches Windows, so neither Win-Tab nor a
        // lone Win-key release can disturb the host.
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x41, 0x41])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)
        ])
        fixture.controller.endGuarding()
    }

    @Test func commandGoesStraightThroughWhenTheToggleIsOff() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.flagsChanged, keyCode: 0x37, flags: .command))
        _ = fixture.controller.handleLocalEvent(keyEvent(.flagsChanged, keyCode: 0x37, flags: []))
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x5B, 0x5B])
    }

    @Test func pointerOverrideChordForcesAbsoluteAndIsSwallowed() {
        let fixture = makeController()
        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .relative, gestureMapping: .scroll)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x25, flags: .command)) == nil)
        #expect(fixture.controller.isPointerModeOverridden)
        #expect(fixture.controller.activePointerMode == .absolute)
        // The configured choice is kept, not overwritten: it is the way back.
        #expect(fixture.controller.pointerConfiguration.pointerMode == .relative)
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x25, flags: .command)) == nil)

        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x25, flags: .command)) == nil)
        #expect(!fixture.controller.isPointerModeOverridden)
        #expect(fixture.controller.activePointerMode == .relative)
        // Never reaches the host as keystrokes, down, up, or toggle back.
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    /// The half the chord used to have no answer for. Forcing absolute over a
    /// configuration that is already absolute changes nothing, which left an
    /// absolute setup with no way back to the game mouse without opening
    /// Settings.
    @Test func pointerOverrideForcesRelativeWhenAbsoluteIsConfigured() {
        let fixture = makeController()
        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .absolute, gestureMapping: .touch)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x25, flags: .command))
        #expect(fixture.controller.activePointerMode == .relative)
        // The gestures are the configured ones either way; only the pointer
        // mode is overridden.
        #expect(fixture.controller.pointerConfiguration.gestureMapping == .touch)

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyUp, keyCode: 0x25, flags: .command))
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x25, flags: .command))
        #expect(fixture.controller.activePointerMode == .absolute)
    }

    @Test func reconfiguringThePointerDoesNotClearTheOverride() {
        let fixture = makeController()
        fixture.controller.togglePointerModeOverride()

        // Settings can hand a new configuration over mid-override; the
        // override stays until its own chord ends it, and it is the new
        // choice it now inverts.
        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .relative, gestureMapping: .scroll)
        #expect(fixture.controller.activePointerMode == .absolute)

        fixture.controller.togglePointerModeOverride()
        #expect(fixture.controller.activePointerMode == .relative)
    }

    @Test func pointerOverrideTogglesReportEachMode() {
        let fixture = makeController()
        var reported: [PointerMode] = []
        fixture.controller.pointerConfiguration = PointerInputConfiguration(
            pointerMode: .relative, gestureMapping: .scroll)
        fixture.controller.onPointerModeOverrideChange = { reported.append($0) }
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x25, flags: .command))
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyUp, keyCode: 0x25, flags: .command))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x25, flags: .command, repeat: true))
        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x25, flags: .command))

        // Two toggles: down, then down again. The repeat and the key-up are
        // swallowed without toggling.
        #expect(reported == [.absolute, .relative])
    }

    @Test func anActionWithNoChordCannotFire() {
        let fixture = makeController()
        fixture.controller.bindings.removeValue(forKey: .overridePointerMode)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(keyEvent(.keyDown, keyCode: 0x25, flags: [.command]))
        #expect(!fixture.controller.isPointerModeOverridden)
        // It is an ordinary key now, so the host gets it as VK_L.
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x4C])
    }

    @Test func twoActionsOnOneChordResolveTheSameWayWhateverTheStorageOrder() {
        // A global edit can leave a host with two actions on one chord until
        // Settings is used to fix it. The keystroke has to pick the action
        // `InputBindings` names for that chord, and not whichever one the
        // dictionary happens to hand back this launch.
        let chord = KeyChord(macKeyCode: 0x25, modifiers: [.command])
        let actions: [InputActionID] = [.stopStream, .quitApp,
                                        .overridePointerMode, .releaseCapture]
        let event = keyEvent(.keyDown, keyCode: 0x25, flags: [.command])

        for rotation in 0..<actions.count {
            let fixture = makeController()
            fixture.controller.bindings = [:]
            for action in actions[rotation...] + actions[..<rotation] {
                fixture.controller.bindings[action] = chord
            }
            #expect(fixture.controller.boundAction(for: event) == .overridePointerMode)
        }

        var shared = InputBindings()
        for action in actions { shared.globalDefaults[action] = chord }
        #expect(shared.action(for: chord) == .overridePointerMode)
    }

    // MARK: - Editing shortcuts

    /// Control-C, Control-V and Control-X are what Windows itself uses and
    /// reach it as the same Control chord they arrived as.
    @Test func capturedControlClipboardChordsReachWindows() {
        for (macKey, windowsKey) in [(0x08, 0x43), (0x09, 0x56), (0x07, 0x58)] {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            // Control goes down first, as `flagsChanged` reports it.
            _ = fixture.controller.handleLocalEvent(flagsEvent(.control))
            #expect(fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: UInt16(macKey), flags: [.control])) == nil)
            #expect(fixture.controller.handleLocalEvent(
                keyEvent(.keyUp, keyCode: UInt16(macKey), flags: [.control])) == nil)

            // Control was already down, so it is left alone and only the letter
            // is pressed and released.
            #expect(fixture.recorder.keyboard.map(\.keyCode)
                    == [0xA2, Int16(windowsKey), Int16(windowsKey)])
            #expect(fixture.recorder.keyboard.map(\.action)
                    == [CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)])
        }
    }

    /// The feature, in one test: Command-C is Control-C on the host.
    @Test func capturedCommandClipboardChordsBecomeControlChords() {
        for (macKey, windowsKey) in [(0x08, 0x43), (0x09, 0x56), (0x07, 0x58)] {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
            #expect(fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: UInt16(macKey), flags: [.command])) == nil)

            #expect(fixture.recorder.keyboard.map(\.keyCode)
                    == [0xA2, Int16(windowsKey), Int16(windowsKey), 0xA2])
            #expect(fixture.recorder.keyboard.map(\.action) == [
                CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
                CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
            ])
            // The Windows key never appears. That is the point: Command-V must
            // not reach Windows as Win-V, which opens clipboard history.
            #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0x5B))
        }
    }

    /// Windows opens the Start menu when the Windows key is released with
    /// nothing pressed in between. A Command chord that was translated leaves
    /// exactly that shape behind unless the press is consumed on both ends.
    @Test func commandReleaseAfterAClipboardChordCannotOpenStart() {
        for suppressesStartMenu in [true, false] {
            let fixture = makeController()
            fixture.controller.suppressesStartMenu = suppressesStartMenu
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: 0x09, flags: [.command]))
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyUp, keyCode: 0x09, flags: [.command]))
            _ = fixture.controller.handleLocalEvent(flagsEvent([]))

            // No Windows key at all, in either direction, whatever the Start
            // menu setting says. The setting decides what a *bare* Command tap
            // means; this Command modified something.
            #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0x5B))
        }
    }

    /// Command keeps meaning the Windows key for everything that is not one of
    /// the three clipboard chords, even in the same hold.
    @Test func anOrdinaryChordAfterAClipboardOneStillGetsTheWindowsKey() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x08, flags: [.command]))
        // Command-E, still holding the same Command. Windows-E opens Explorer
        // and has nothing to do with the clipboard.
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x0E, flags: [.command]))
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        // Copy first, then a properly paired Windows-key press and release
        // around VK_E.
        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0xA2, 0x43, 0x43, 0xA2, 0x5B, 0x45, 0x5B])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP),
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP)
        ])
    }

    @Test func clipboardChordRepeatsAndKeyUpsDoNotDuplicateTheOperation() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x08, flags: [.command])) == nil)
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x08, flags: [.command], repeat: true)) == nil)
        // The key-up usually arrives after the modifier is already gone, so it
        // is matched on the key alone.
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x08)) == nil)

        // One copy, not three.
        #expect(fixture.recorder.keyboard.filter { $0.keyCode == 0x43 }.count == 2)
    }

    @Test func additionalModifiersAreNotTranslated() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // Shift-Command-C is a different chord and belongs to whatever Windows
        // binds it to. Same for Option-Command-V.
        _ = fixture.controller.handleLocalEvent(flagsEvent([.command, .shift]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x08, flags: [.command, .shift]))

        // The ordinary key path: the withheld Windows key is flushed, then the
        // letter itself. No Control chord was synthesized.
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA0, 0x5B, 0x43])
        #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0xA2))
    }

    /// Caps Lock, Globe, and the left/right device bits are not part of a
    /// chord, so a Command-V pressed with Caps Lock on is still Command-V.
    @Test func deviceAndLockFlagsDoNotChangeTheChord() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x09,
                     flags: [.command, .capsLock, .function]))
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA2, 0x56, 0x56, 0xA2])
    }

    @Test func uncapturedCommandClipboardChordsStayWithMacOS() {
        let fixture = makeController()
        fixture.controller.beginGuarding()
        defer { fixture.controller.endGuarding() }

        for macKey in [0x08, 0x09, 0x07] {
            let event = keyEvent(.keyDown, keyCode: UInt16(macKey), flags: [.command])
            // Handed back to AppKit, which is what makes Command-C copy from
            // the Mac after Command-U has released capture, even though the
            // stream window is still key.
            #expect(fixture.controller.handleLocalEvent(event) === event)
        }
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func pointerOnlyHoverCaptureLeavesClipboardChordsToTheForegroundApp() {
        // Hover capture owns pointer events while another window keeps keyboard
        // focus. Taking Command-C here would steal it from whatever the user is
        // actually typing in.
        let fixture = makeController(streamWindowIsKey: { false })
        fixture.controller.startCaptureFromHover()
        defer { fixture.controller.endGuarding() }
        #expect(fixture.controller.isCapturing)

        let event = keyEvent(.keyDown, keyCode: 0x08, flags: [.command])
        #expect(fixture.controller.handleLocalEvent(event) === event)
        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func aPasteThatMustWaitSendsNothingUntilItIsInjected() {
        var decisions: [ClipboardPasteDecision] = [.wait]
        let fixture = makeController(clipboardPaste: {
            decisions.isEmpty ? .sendNow : decisions.removeFirst()
        })
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
        #expect(fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x09, flags: [.command])) == nil)
        // Swallowed whole: no paste, and no stray Windows key either.
        #expect(fixture.recorder.keyboard.isEmpty)

        // The coordinator's acknowledgement arrives and injects one complete
        // operation, which does not depend on what is held now.
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))
        fixture.controller.injectClipboardPaste()
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA2, 0x56, 0x56, 0xA2])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
        ])
    }

    /// A deferred paste that lands while the user is holding something else
    /// must still be Control-V, and must put the host back where it found it.
    @Test func aDeferredPasteStepsAroundOtherHeldModifiers() {
        let fixture = makeController(clipboardPaste: { .sendNow })
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.shift))
        fixture.controller.injectClipboardPaste()

        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0xA0, 0xA0, 0xA2, 0x56, 0x56, 0xA2, 0xA0])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN),  // the user's Shift
            CChar(KEY_ACTION_UP),  // stepped aside
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP),
            CChar(KEY_ACTION_DOWN)  // and put back
        ])
    }

    /// AppKit can match an Edit-menu key equivalent before the local monitor
    /// runs. Both routes call the same implementation, and the same keystroke
    /// must not fire twice.
    @Test func theResponderRouteCannotRepeatWhatTheMonitorAlreadyDid() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        let event = keyEvent(.keyDown, keyCode: 0x08, flags: [.command], timestamp: 42)
        _ = fixture.controller.handleLocalEvent(event)
        let sentByMonitor = fixture.recorder.keyboard.count
        #expect(sentByMonitor > 0)

        // Same keystroke, arriving through `copy:`.
        #expect(!fixture.controller.performEditingShortcut(.copy, eventTimestamp: 42))
        #expect(fixture.recorder.keyboard.count == sentByMonitor)

        // A different keystroke does go through.
        #expect(fixture.controller.performEditingShortcut(.copy, eventTimestamp: 43))
        #expect(fixture.recorder.keyboard.count > sentByMonitor)
    }

    @Test func editingTranslationsCanBeDisabled() {
        let fixture = makeController()
        fixture.controller.translatesEditingShortcuts = false
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x08, flags: [.command]))

        // Command-C follows the ordinary input path as Windows-C. No
        // synthesized Control-C is sent, and the responder route is disabled
        // by the same switch.
        #expect(fixture.recorder.keyboard.map(\.keyCode).contains(0x5B))
        #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0xA2))
        #expect(!fixture.controller.performEditingShortcut(.copy,
                                                            eventTimestamp: 42))

        let navigation = makeController()
        navigation.controller.translatesEditingShortcuts = false
        navigation.controller.startCapture()
        defer { navigation.controller.endGuarding() }

        _ = navigation.controller.handleLocalEvent(flagsEvent([.option, .shift]))
        _ = navigation.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7C, flags: [.option, .shift]))

        // Shift-Option-Right also stays on the ordinary path as
        // Shift-Alt-Right instead of becoming Shift-Control-Right.
        #expect(navigation.recorder.keyboard.map(\.keyCode).contains(0xA4))
        #expect(navigation.recorder.keyboard.map(\.keyCode).contains(0x27))
        #expect(!navigation.recorder.keyboard.map(\.keyCode).contains(0xA2))
    }

    // MARK: - Undo, redo and select all

    @Test func commandZAndBothRedoSpellingsBecomeTheirWindowsChords() {
        // Windows spells redo Control-Y, so both of the Mac's spellings arrive
        // as Control-Y rather than as Control-Shift-Z, which Explorer, Office
        // and the shell do not answer.
        let cases: [(UInt16, NSEvent.ModifierFlags, Int16)] = [
            (0x06, [.command], 0x5A),           // Command-Z, undo
            (0x06, [.command, .shift], 0x59),   // Shift-Command-Z, redo
            (0x10, [.command], 0x59),           // Command-Y, redo
            (0x00, [.command], 0x41)            // Command-A, select all
        ]
        for (macKey, flags, windowsKey) in cases {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(flags))
            let sentByModifiers = fixture.recorder.keyboard.count
            #expect(fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: macKey, flags: flags)) == nil)

            // Control-Y is the whole redo chord, so a Shift the user is
            // holding for the Mac's spelling steps aside rather than turning
            // it into Control-Shift-Y, and is put back after.
            let expected: [Int16] = flags.contains(.shift)
                ? [0xA0, 0xA2, windowsKey, windowsKey, 0xA2, 0xA0]
                : [0xA2, windowsKey, windowsKey, 0xA2]
            #expect(Array(fixture.recorder.keyboard.map(\.keyCode)
                .dropFirst(sentByModifiers)) == expected)
            #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0x5B))
        }
    }

    @Test func controlZAndControlYAreLeftAloneForTheHost() {
        // They are already the Windows chords. Claiming them would only take
        // their key repeat away from the host and give it to this Mac.
        for (macKey, windowsKey) in [(0x06, 0x5A), (0x10, 0x59)] {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(.control))
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: UInt16(macKey), flags: [.control]))
            #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA2, Int16(windowsKey)])
        }
    }

    @Test func undoRepeatsWhileHeldAndCopyDoesNot() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x06, flags: [.command]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x06, flags: [.command], repeat: true))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x06, flags: [.command], repeat: true))
        // Three undos: holding Command-Z on a Mac keeps undoing, and so should
        // holding it over a streamed desktop. Down and up each time.
        #expect(fixture.recorder.keyboard.filter { $0.keyCode == 0x5A }.count == 6)
    }

    // MARK: - Moving and selecting text

    /// Option-arrow is by word on a Mac and Control-arrow on Windows.
    @Test func optionArrowsBecomeControlArrows() {
        let cases: [(UInt16, Int16)] = [
            (0x7B, 0x25), (0x7C, 0x27), (0x7E, 0x26), (0x7D, 0x28)
        ]
        for (macKey, windowsKey) in cases {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: macKey, flags: [.option, .function]))

            // Alt went down with Option, so the chord lifts it first. The
            // unassigned 0xE8 goes in between: a down and an up with nothing
            // in between is what Windows reads as a bare Alt tap, and that
            // focuses the menu bar over whatever the user was editing.
            #expect(fixture.recorder.keyboard.map(\.keyCode)
                    == [0xA4, 0xE8, 0xE8, 0xA4, 0xA2, windowsKey, windowsKey, 0xA2])
            #expect(fixture.recorder.keyboard.map(\.action) == [
                CChar(KEY_ACTION_DOWN),
                CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP),
                CChar(KEY_ACTION_UP),
                CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
                CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
            ])
        }
    }

    @Test func shiftExtendsTheSelectionWithoutBeingDisplaced() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent([.option, .shift]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7C, flags: [.option, .shift, .function]))

        // Shift is part of the chord, so it stays down throughout: it must be
        // down continuously for the capital letters somebody is typing. Alt
        // is taken off behind the mask key and isn't put back.
        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0xA0, 0xA4, 0xE8, 0xE8, 0xA4, 0xA2, 0x27, 0x27, 0xA2])
    }

    /// Command-arrow is to the end of the line or the document on a Mac, which
    /// Windows spells with Home and End rather than with an arrow at all.
    @Test func commandArrowsBecomeHomeAndEnd() {
        // mac key, flags, expected Windows keys after the modifier events
        let cases: [(UInt16, NSEvent.ModifierFlags, [Int16])] = [
            // Command-Left is Home; Command-Right is End.
            (0x7B, [.command], [0x24, 0x24]),
            (0x7C, [.command], [0x23, 0x23]),
            // Command-Up and Command-Down are the document ends, which need
            // Control alongside.
            (0x7E, [.command], [0xA2, 0x24, 0x24, 0xA2]),
            (0x7D, [.command], [0xA2, 0x23, 0x23, 0xA2]),
            // Shift extends, and needs no Control of its own for a line end.
            (0x7B, [.command, .shift], [0x24, 0x24]),
            (0x7D, [.command, .shift], [0xA2, 0x23, 0x23, 0xA2])
        ]
        for (macKey, flags, expected) in cases {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(flags))
            let sentByModifiers = fixture.recorder.keyboard.count
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: macKey,
                         flags: flags.union(.function)))

            #expect(Array(fixture.recorder.keyboard.map(\.keyCode)
                .dropFirst(sentByModifiers)) == expected)
            // Command-arrow was Win-arrow, which snaps windows. It must not
            // reach Windows as that any more.
            #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0x5B))
        }
    }

    @Test func optionDeleteRemovesAWordOnEitherSide() {
        // Option-Delete is Control-Backspace; Option-Forward-Delete is
        // Control-Delete.
        for (macKey, windowsKey) in [(0x33, 0x08), (0x75, 0x2E)] {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: UInt16(macKey), flags: [.option]))

            #expect(fixture.recorder.keyboard.map(\.keyCode)
                    == [0xA4, 0xE8, 0xE8, 0xA4,
                        0xA2, Int16(windowsKey), Int16(windowsKey), 0xA2])
        }
    }

    @Test func commandDeleteTakesTheRestOfTheLineInEitherDirection() {
        // Command-Delete is delete to the start of the line and
        // Command-Forward-Delete is delete to the end of it, which Windows
        // spells as a selection and then a delete: Shift-Home then Backspace,
        // Shift-End then Delete.
        for (macKey, boundary, deleteKey) in [(0x33, 0x24, 0x08),
                                              (0x75, 0x23, 0x2E)] {
            let fixture = makeController()
            fixture.controller.startCapture()
            defer { fixture.controller.endGuarding() }

            _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: UInt16(macKey), flags: [.command]))

            // Shift down, boundary key, shift up, then the delete on its own.
            #expect(fixture.recorder.keyboard.map(\.keyCode)
                    == [0xA0, Int16(boundary), Int16(boundary), 0xA0,
                        Int16(deleteKey), Int16(deleteKey)])
            // The Windows key never crosses: its withheld press is thrown away
            // with the chord, so this cannot land in the Start menu.
            #expect(!fixture.recorder.keyboard.map(\.keyCode).contains(0x5B))
        }
    }

    @Test func aHeldCommandDeleteDoesNotEatLineAfterLine() {
        // The repeat is swallowed. A second pass would select nothing and its
        // Backspace would take the line break, pulling the line above into
        // this one for as long as the key was held.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x33, flags: [.command]))
        let afterFirst = fixture.recorder.keyboard.count
        for _ in 0..<4 {
            _ = fixture.controller.handleLocalEvent(
                keyEvent(.keyDown, keyCode: 0x33, flags: [.command],
                         repeat: true))
        }

        #expect(fixture.recorder.keyboard.count == afterFirst)
    }

    // MARK: - Caps Lock

    /// Windows flips Caps Lock on the key down and ignores the release, so a
    /// transition forwarded literally only worked in one direction: on took a
    /// press and worked, off sent a release the host discarded, and the press
    /// after that turned the host off. One press to enable and two to disable.
    @Test func everyCapsLockTransitionIsACompletePress() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        // On, off, on: three physical presses, three toggles.
        _ = fixture.controller.handleLocalEvent(flagsEvent(.capsLock))
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))
        _ = fixture.controller.handleLocalEvent(flagsEvent(.capsLock))

        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0x14, 0x14, 0x14, 0x14, 0x14, 0x14])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP),
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP),
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func capsLockIsNotReleasedWhenCaptureEnds() {
        // It was never held, so a synthetic release on teardown would be a
        // key-up the host never saw a press for.
        let fixture = makeController()
        fixture.controller.startCapture()
        _ = fixture.controller.handleLocalEvent(flagsEvent(.capsLock))
        let afterToggle = fixture.recorder.keyboard.count

        fixture.controller.stopCapture()
        fixture.controller.endGuarding()

        #expect(fixture.recorder.keyboard.count == afterToggle)
    }

    // MARK: - Option and Command around translated chords

    @Test func optionReachesWindowsOnThePressLikeControl() {
        // Games read a held Alt on its own: free look, item labels, a ping
        // wheel. The press can't wait for another key to arrive.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA4])
        #expect(fixture.recorder.keyboard.map(\.action) == [CChar(KEY_ACTION_DOWN)])

        // Let go alone, it's still a bare Alt, which focuses the Windows menu
        // bar the way it does on a PC keyboard.
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA4, 0xA4])
        #expect(fixture.recorder.keyboard.map(\.action)
                == [CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)])
    }

    @Test func optionWithAnOrdinaryKeyStillReachesWindowsAsAlt() {
        // Alt-F4 and every other Alt chord has to keep working.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x0E, flags: [.option]))  // E
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0xA4, 0x45, 0xA4])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func releasingOptionAfterAnArrowChordSendsNothing() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7B, flags: [.option, .function]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x7B, flags: [.option, .function]))
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        // The chord already released Alt. A second release here would arrive
        // with no press behind it.
        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0xA4, 0xE8, 0xE8, 0xA4, 0xA2, 0x25, 0x25, 0xA2])
    }

    @Test func aRepeatingArrowChordLiftsAltOnce() {
        // Holding Option-Left walks word by word. Only the first press has an
        // Alt on the host to take off.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7B, flags: [.option, .function]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7B, flags: [.option, .function], repeat: true))

        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0xA4, 0xE8, 0xE8, 0xA4,
                    0xA2, 0x25, 0x25, 0xA2,
                    0xA2, 0x25, 0x25, 0xA2])
    }

    @Test func anOrdinaryKeyAfterAnArrowChordGetsItsAltBack() {
        // Option-Left then Option-F4 in one hold. The first took the press
        // back; the second still wants Alt.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7B, flags: [.option, .function]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x0E, flags: [.option]))
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0xA4, 0xE8, 0xE8, 0xA4, 0xA2, 0x25, 0x25, 0xA2, 0xA4, 0x45, 0xA4])
        #expect(fixture.recorder.keyboard.suffix(3).map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func aClickAfterAnArrowChordGetsItsAltBack() {
        // Alt-drag orbits in a 3D application and Alt-scroll zooms in plenty of
        // others. Neither presses a key, so after an Option-Left in the same
        // hold the pointer event itself has to put Alt back.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7B, flags: [.option, .function]))
        let afterChord = fixture.recorder.keyboard.count

        _ = fixture.controller.handleLocalEvent(
            mouseEvent(.leftMouseDown, buttonNumber: 0, flags: [.option]))
        #expect(Array(fixture.recorder.keyboard.dropFirst(afterChord).map(\.keyCode)) == [0xA4])

        // Releasing Option now pairs with that press.
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))
        #expect(Array(fixture.recorder.keyboard.dropFirst(afterChord).map(\.keyCode))
                == [0xA4, 0xA4])
        #expect(Array(fixture.recorder.keyboard.dropFirst(afterChord).map(\.action))
                == [CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)])
    }

    @Test func aDeferredPasteTakesAHeldAltOffForGood() {
        // The paste lands while Option is held. Stepping Alt aside and putting
        // it back would leave a press whose release, later, reads as a bare
        // tap.
        let fixture = makeController(clipboardPaste: { .sendNow })
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.option))
        fixture.controller.injectClipboardPaste()
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0xA4, 0xE8, 0xE8, 0xA4, 0xA2, 0x56, 0x56, 0xA2])
    }

    @Test func aCommandChordAfterWinELetsTheWindowsKeyGo() {
        // Command-E puts the Windows key on the host. Command-C in the same
        // hold is Control-C, and the Windows key has to come off first or it
        // stays down after Command is released.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.command))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x0E, flags: [.command]))  // E
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x0E, flags: [.command]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x08, flags: [.command]))  // C
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        #expect(fixture.recorder.keyboard.map(\.keyCode)
                == [0x5B, 0x45, 0x45, 0xE8, 0xE8, 0x5B, 0xA2, 0x43, 0x43, 0xA2])
        #expect(fixture.recorder.keyboard.filter { $0.keyCode == 0x5B }.map(\.action)
                == [CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_UP)])
    }

    @Test func capsLockIsNeverLiftedOutOfTheWay() {
        // Caps Lock is a toggle, not a held modifier: Windows flips it on the
        // press, so releasing and re-pressing it would turn it on rather than
        // restore it. It has to be left alone even though the modifier
        // translator lists it as down.
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent(.capsLock))
        let afterCapsLock = fixture.recorder.keyboard.count
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x09, flags: [.command, .capsLock]))

        #expect(Array(fixture.recorder.keyboard.map(\.keyCode)
            .dropFirst(afterCapsLock)) == [0xA2, 0x56, 0x56, 0xA2])
        // VK_CAPITAL never moves.
        #expect(!Array(fixture.recorder.keyboard.map(\.keyCode)
            .dropFirst(afterCapsLock)).contains(0x14))
    }

    @Test func aCommandHeldAsCaptureStartsIsNeverReleasedOnTheHost() {
        // Command-U hands the pointer back, and the same chord takes it again
        // with Command still down. The host never saw that press, and a
        // Windows-key release with nothing before it opens the Start menu.
        let fixture = makeController(modifiersHeldAtCapture: .command)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func endingCaptureWithACommandHeldFromBeforeItStartedSendsNothing() {
        // A hover capture can start while Command is held for another
        // application. Ending it must not put a Windows-key release, or the
        // mask key in front of one, into the game behind it.
        let fixture = makeController(modifiersHeldAtCapture: .command)
        fixture.controller.startCapture()
        fixture.controller.stopCapture()
        fixture.controller.endGuarding()

        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func aCommandHeldFromBeforeCaptureStillModifiesTheNextKey() {
        // Holding Command through the capture and pressing E is Win-E, the
        // same as if the press had been seen. Its release then pairs with it.
        let fixture = makeController(modifiersHeldAtCapture: .command)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x0E, flags: .command))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyUp, keyCode: 0x0E, flags: .command))
        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x5B, 0x45, 0x45, 0x5B])
        #expect(fixture.recorder.keyboard.map(\.action) == [
            CChar(KEY_ACTION_DOWN), CChar(KEY_ACTION_DOWN),
            CChar(KEY_ACTION_UP), CChar(KEY_ACTION_UP)
        ])
    }

    @Test func anOptionHeldAsCaptureStartsSendsNoAltRelease() {
        let fixture = makeController(modifiersHeldAtCapture: .option)
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(flagsEvent([]))

        #expect(fixture.recorder.keyboard.isEmpty)
    }

    @Test func aBareArrowIsStillJustAnArrow() {
        let fixture = makeController()
        fixture.controller.startCapture()
        defer { fixture.controller.endGuarding() }

        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7C, flags: [.function]))
        _ = fixture.controller.handleLocalEvent(
            keyEvent(.keyDown, keyCode: 0x7C, flags: [.shift, .function]))
        // Nothing is translated: VK_RIGHT twice, and no synthesized Control.
        #expect(fixture.recorder.keyboard.map(\.keyCode) == [0x27, 0x27])
    }

    @Test func theResponderRouteDoesNothingWithoutCapture() {
        let fixture = makeController()
        fixture.controller.beginGuarding()
        defer { fixture.controller.endGuarding() }

        #expect(!fixture.controller.performEditingShortcut(.paste, eventTimestamp: 1))
        #expect(fixture.recorder.keyboard.isEmpty)
    }
}

@MainActor
private func makeController(
    clipboardPaste: (@MainActor () -> ClipboardPasteDecision)? = nil,
    cursorTarget: CursorCaptureTarget? = nil,
    expose: any ExposeWatching = NoopExposeWatch(),
    pointerSink: any PointerEventSink = MoonlightPointerEventSink(),
    streamWindowIsKey: (@MainActor () -> Bool)? = nil,
    modifiersHeldAtCapture: NSEvent.ModifierFlags = []
) -> (controller: StreamInputController, recorder: InputRecorder,
      shortcuts: ShortcutRecorder, cursor: CursorRecorder) {
    let recorder = InputRecorder()
    let shortcuts = ShortcutRecorder()
    let cursor = CursorRecorder()
    let controller = StreamInputController(
        sendKeyboardEvent: { keyCode, action, modifiers in
            recorder.keyboard.append(KeyboardRecord(
                keyCode: keyCode,
                action: action,
                modifiers: modifiers
            ))
        },
        sendMouseButtonEvent: { action, button in
            recorder.mouse.append(MouseRecord(action: action, button: button))
        },
        currentModifierFlags: { modifiersHeldAtCapture },
        cursor: cursor,
        systemShortcuts: shortcuts,
        expose: expose,
        pointerSink: pointerSink,
        cursorTarget: { cursorTarget },
        streamWindowIsKey: streamWindowIsKey
    )
    controller.clipboardPasteDecision = clipboardPaste
    controller.macPointerLocationOverride = { idlePointer }
    controller.pressedMouseButtonsOverride = { 0 }
    controller.suppressesGameControllerMouse = true
    return (controller, recorder, shortcuts, cursor)
}

/// Where the Mac pointer is, for every test that does not say.
///
/// The controller consults the live pointer and the live mouse-button state in
/// a dozen gates, and both belong to whoever is using the Mac: they change
/// while the suite is running, so an unpinned run is asking whether the pointer
/// happened to be over a viewport a test invented and whether a button happened
/// to be down at that instant. Unpinned, a different test in this file failed
/// on each of four consecutive runs while every one of them passed on its own.
///
/// Far outside every viewport these tests use, which is the state they were
/// written against: hover and capture entrances are driven by calling the
/// controller, not by putting a pointer somewhere. A test whose subject *is*
/// the pointer's position sets ``StreamInputController/macPointerLocationOverride``
/// itself, and one about a held button sets
/// ``StreamInputController/pressedMouseButtonsOverride``.
private let idlePointer = CGPoint(x: -100_000, y: -100_000)

private final class ControllableExposeWatch: ExposeWatching {
    private var onChange: (@MainActor (Bool) -> Void)?

    func start(onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
    }

    func stop() {
        onChange = nil
    }

    @MainActor func setShowing(_ showing: Bool) {
        onChange?(showing)
    }
}

private func keyEvent(
    _ type: NSEvent.EventType,
    keyCode: UInt16,
    flags: NSEvent.ModifierFlags = [],
    repeat isARepeat: Bool = false,
    timestamp: TimeInterval = 0
) -> NSEvent {
    NSEvent.keyEvent(
        with: type,
        location: .zero,
        modifierFlags: flags,
        timestamp: timestamp,
        windowNumber: 0,
        context: nil,
        characters: "",
        charactersIgnoringModifiers: "",
        isARepeat: isARepeat,
        keyCode: keyCode
    )!
}

/// A `flagsChanged` carrying the modifiers now held. The key code is the left
/// Command key's and is ignored: the controller diffs the flags rather than
/// reading the key, because macOS says which modifier is down and not which
/// side of the keyboard it was on.
private func flagsEvent(_ flags: NSEvent.ModifierFlags) -> NSEvent {
    keyEvent(.flagsChanged, keyCode: 0x37, flags: flags)
}

private func mouseEvent(_ type: NSEvent.EventType, buttonNumber _: Int,
                        flags: NSEvent.ModifierFlags = []) -> NSEvent {
    NSEvent.mouseEvent(
        with: type,
        location: .zero,
        modifierFlags: flags,
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        eventNumber: 0,
        clickCount: 1,
        pressure: 1
    )!
}

private func mouseMovedEvent(deltaX: Int64,
                             deltaY: Int64,
                             timestamp: TimeInterval = 0) -> NSEvent {
    let event = CGEvent(
        mouseEventSource: nil,
        mouseType: .mouseMoved,
        mouseCursorPosition: .zero,
        mouseButton: .left)!
    if timestamp > 0 {
        event.timestamp = UInt64(timestamp * Double(NSEC_PER_SEC))
    }
    event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
    event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
    return NSEvent(cgEvent: event)!
}

@MainActor
private final class InputRecorder {
    var keyboard: [KeyboardRecord] = []
    var mouse: [MouseRecord] = []
}

private final class ShortcutRecorder: @unchecked Sendable, SystemShortcutCapturing {
    private let lock = NSLock()
    private var isEngaged = false
    private var engagementCount = 0
    private var releaseCount = 0

    var engagements: Int {
        lock.withLock { engagementCount }
    }

    var releases: Int {
        lock.withLock { releaseCount }
    }

    func engage() {
        lock.withLock {
            guard !isEngaged else { return }
            isEngaged = true
            engagementCount += 1
        }
    }

    func release() {
        lock.withLock {
            guard isEngaged else { return }
            isEngaged = false
            releaseCount += 1
        }
    }
}

private struct CursorCaptureRecord: Equatable {
    var association: CursorCaptureAssociation
    var target: CursorCaptureTarget?
    var tracksRelativeMotion: Bool
}

private final class CursorRecorder: @unchecked Sendable, CursorCapturing {
    private let lock = NSLock()
    private var recordedCaptures: [CursorCaptureRecord] = []
    private var recordedReleasePoints: [CGPoint?] = []
    private var recordedRelativeMotionRebase: RelativeMotionRebase?

    var relativeMotionRebase: RelativeMotionRebase? {
        get { lock.withLock { recordedRelativeMotionRebase } }
        set { lock.withLock { recordedRelativeMotionRebase = newValue } }
    }

    var captures: [CursorCaptureRecord] {
        lock.withLock { recordedCaptures }
    }

    var releases: Int {
        lock.withLock { recordedReleasePoints.count }
    }

    var releasePoints: [CGPoint?] {
        lock.withLock { recordedReleasePoints }
    }

    func beginCapture(association: CursorCaptureAssociation,
                      at target: CursorCaptureTarget?,
                      tracksRelativeMotion: Bool) -> RelativeMotionRebase? {
        lock.withLock {
            recordedCaptures.append(CursorCaptureRecord(
                association: association,
                target: target,
                tracksRelativeMotion: tracksRelativeMotion))
            guard tracksRelativeMotion, target != nil else { return nil }
            return recordedRelativeMotionRebase
        }
    }

    func release(atAppKitScreenPoint point: CGPoint?) {
        lock.withLock { recordedReleasePoints.append(point) }
    }

}

private struct KeyboardRecord: Equatable {
    var keyCode: Int16
    var action: CChar
    var modifiers: CChar
}

private struct MouseRecord: Equatable {
    var action: CChar
    var button: Int32
}

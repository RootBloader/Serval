import CMoonlight
import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

// These tests drive the C function pointers the session hands to
// LiStartConnection, with synthesized decode units and audio samples. No
// connection is made and nothing touches the network: what is under test is
// the thunk layer, the buffer translation, and the lifetime guard that keeps a
// callback arriving after teardown from touching a freed object.
//
// The suite is serialized because the callback target is process-wide, exactly
// as it is in the C core.

// MARK: - Recording renderers

private struct RecordedBuffer: Hashable {
    var type: VideoBufferType
    var bytes: [UInt8]
}

private struct RecordedFrame: Hashable {
    var buffers: [RecordedBuffer]
    var timing: VideoFrameTiming
}

private struct RecordedVideoSetup: Hashable {
    var format: VideoFormat
    var width: Int
    var height: Int
    var refreshRate: Int
}

private final class RecordingVideoRenderer: VideoRenderer, Sendable {
    struct Log {
        var setups: [RecordedVideoSetup] = []
        var frames: [RecordedFrame] = []
        var starts = 0
        var stops = 0
        var cleanups = 0
        var acceptsSetup = true
        var acceptsFrames = true
    }

    let log = Mutex(Log())

    func setup(format: VideoFormat, width: Int, height: Int, refreshRate: Int) -> Bool {
        log.withLock { log in
            log.setups.append(RecordedVideoSetup(format: format, width: width,
                                                 height: height, refreshRate: refreshRate))
            return log.acceptsSetup
        }
    }

    func start() { log.withLock { $0.starts += 1 } }
    func stop() { log.withLock { $0.stops += 1 } }
    func cleanup() { log.withLock { $0.cleanups += 1 } }

    func submit(units: [VideoBuffer], timing: VideoFrameTiming) -> Bool {
        // Copying here is not a test convenience: the buffers are the core's
        // and die when this returns.
        let buffers = units.map { RecordedBuffer(type: $0.type, bytes: Array($0.bytes)) }
        return log.withLock { log in
            log.frames.append(RecordedFrame(buffers: buffers, timing: timing))
            return log.acceptsFrames
        }
    }
}

private final class RecordingAudioRenderer: AudioRenderer, Sendable {
    struct Log {
        var setups: [(configuration: AudioConfiguration, opus: OpusStreamConfiguration)] = []
        var samples: [[UInt8]] = []
        var starts = 0
        var stops = 0
        var cleanups = 0
        var acceptsSetup = true
    }

    let log = Mutex(Log())

    func setup(configuration: AudioConfiguration, opus: OpusStreamConfiguration) -> Bool {
        log.withLock { log in
            log.setups.append((configuration, opus))
            return log.acceptsSetup
        }
    }

    func start() { log.withLock { $0.starts += 1 } }
    func stop() { log.withLock { $0.stops += 1 } }
    func cleanup() { log.withLock { $0.cleanups += 1 } }

    func play(sample: UnsafeRawBufferPointer) {
        let copy = Array(sample)
        log.withLock { $0.samples.append(copy) }
    }
}

// MARK: - Synthesized C input

/// Builds a `DECODE_UNIT` with a real `LENTRY` chain and hands it to `body`.
/// Everything it points at dies when `body` returns, which is exactly the
/// contract the core gives the renderer.
private func withDecodeUnit(_ entries: [(type: Int32, bytes: [UInt8])],
                            frameNumber: Int32 = 1,
                            receiveTimeUs: UInt64 = 0,
                            enqueueTimeUs: UInt64 = 0,
                            presentationTimeUs: UInt64 = 0,
                            rtpTimestamp: UInt32 = 0,
                            hostProcessingLatency: UInt16 = 0,
                            _ body: (PDECODE_UNIT) -> Void) {
    var payloads: [UnsafeMutablePointer<CChar>] = []
    for entry in entries {
        let payload = UnsafeMutablePointer<CChar>.allocate(capacity: max(entry.bytes.count, 1))
        for (index, byte) in entry.bytes.enumerated() {
            payload[index] = CChar(bitPattern: byte)
        }
        payloads.append(payload)
    }
    defer { payloads.forEach { $0.deallocate() } }

    let chain = UnsafeMutablePointer<LENTRY>.allocate(capacity: max(entries.count, 1))
    defer { chain.deallocate() }
    for index in entries.indices {
        chain[index] = LENTRY()
        chain[index].data = payloads[index]
        chain[index].length = Int32(entries[index].bytes.count)
        chain[index].bufferType = entries[index].type
        chain[index].next = index + 1 < entries.count ? chain.advanced(by: index + 1) : nil
    }

    var unit = DECODE_UNIT()
    unit.frameNumber = frameNumber
    unit.frameType = entries.contains { $0.type != BUFFER_TYPE_PICDATA } ? FRAME_TYPE_IDR : FRAME_TYPE_PFRAME
    unit.receiveTimeUs = receiveTimeUs
    unit.enqueueTimeUs = enqueueTimeUs
    unit.presentationTimeUs = presentationTimeUs
    unit.rtpTimestamp = rtpTimestamp
    unit.frameHostProcessingLatency = hostProcessingLatency
    unit.fullLength = Int32(entries.reduce(0) { $0 + $1.bytes.count })
    unit.bufferList = entries.isEmpty ? nil : chain
    withUnsafeMutablePointer(to: &unit) { body($0) }
}

private func stereoOpusConfiguration() -> OPUS_MULTISTREAM_CONFIGURATION {
    var opus = OPUS_MULTISTREAM_CONFIGURATION()
    opus.sampleRate = 48_000
    opus.channelCount = 2
    opus.streams = 1
    opus.coupledStreams = 1
    opus.samplesPerFrame = 240
    withUnsafeMutableBytes(of: &opus.mapping) { mapping in
        for index in 0..<mapping.count {
            mapping[index] = UInt8(index)
        }
    }
    return opus
}

private func withPublishedBridge(_ body: (SessionBridge, RecordingVideoRenderer, RecordingAudioRenderer) -> Void) {
    let video = RecordingVideoRenderer()
    let audio = RecordingAudioRenderer()
    let bridge = SessionBridge(video: video, audio: audio)
    #expect(ActiveSession.adopt(bridge))
    defer { ActiveSession.resign(bridge) }
    body(bridge, video, audio)
}

// MARK: - Tests

@Suite(.serialized) struct SessionBridgeTests {
    @Test func videoCallbacksReachTheRenderer() {
        withPublishedBridge { _, video, _ in
            let callbacks = SessionCallbacks.video
            #expect(callbacks.setup!(VIDEO_FORMAT_H265_MAIN10, 3840, 2160, 60, nil, 0) == 0)
            callbacks.start!()
            callbacks.stop!()
            callbacks.cleanup!()

            let log = video.log.withLock { $0 }
            #expect(log.setups == [RecordedVideoSetup(format: .h265Main10, width: 3840,
                                                      height: 2160, refreshRate: 60)])
            #expect(log.starts == 1)
            #expect(log.stops == 1)
            #expect(log.cleanups == 1)
        }
    }

    // The capabilities field is part of the negotiated contract with the
    // host: direct submit removes the core's decode-unit queue, and the three
    // reference-frame-invalidation flags let a network frame loss recover
    // through a partial refresh instead of a full IDR, one flag per codec the
    // renderer decodes. Exact equality is deliberate, so any capability
    // added or dropped shows up here and gets the same scrutiny.
    @Test func videoCapabilitiesAdvertiseDirectSubmitAndPerCodecRFI() {
        #expect(SessionCallbacks.video.capabilities ==
            CAPABILITY_DIRECT_SUBMIT
            | CAPABILITY_REFERENCE_FRAME_INVALIDATION_AVC
            | CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC
            | CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1)
    }

    // Zero holds the host to 5 ms audio packets; arbitrary-duration support
    // needs a renderer that reads samplesPerFrame.
    @Test func audioCapabilitiesAdvertiseNothing() {
        #expect(SessionCallbacks.audio.capabilities == 0)
    }

    @Test func aRendererThatRefusesSetupFailsTheStage() {
        withPublishedBridge { _, video, _ in
            video.log.withLock { $0.acceptsSetup = false }
            #expect(SessionCallbacks.video.setup!(VIDEO_FORMAT_H264, 1920, 1080, 60, nil, 0) != 0)
        }
    }

    @Test func anIdrFrameArrivesAsParameterSetsThenPicture() {
        withPublishedBridge { _, video, _ in
            let submit = SessionCallbacks.video.submitDecodeUnit!
            withDecodeUnit([(BUFFER_TYPE_VPS, [0x00, 0x00, 0x00, 0x01, 0x40]),
                            (BUFFER_TYPE_SPS, [0x00, 0x00, 0x00, 0x01, 0x42]),
                            (BUFFER_TYPE_PPS, [0x00, 0x00, 0x00, 0x01, 0x44]),
                            (BUFFER_TYPE_PICDATA, [0x00, 0x00, 0x00, 0x01, 0x26, 0xAA])],
                           frameNumber: 42,
                           receiveTimeUs: 5_500_000,
                           presentationTimeUs: 1_234_567) { unit in
                #expect(submit(unit) == DR_OK)
            }

            let frames = video.log.withLock { $0.frames }
            #expect(frames.count == 1)
            let frame = frames[0]
            #expect(frame.buffers.map(\.type) == [.vps, .sps, .pps, .picture])
            #expect(frame.buffers[0].bytes == [0x00, 0x00, 0x00, 0x01, 0x40])
            #expect(frame.buffers[3].bytes == [0x00, 0x00, 0x00, 0x01, 0x26, 0xAA])
            #expect(frame.timing.frameNumber == 42)
            // Microseconds all the way through now. Rounding these to
            // milliseconds at the bridge is what threw away the host's
            // capture time and quantised the frame interval.
            #expect(frame.timing.receiveTimeUs == 5_500_000)
            #expect(frame.timing.presentationTimeUs == 1_234_567)
        }
    }

    /// The host reports how long it spent capturing and encoding each frame,
    /// and the core measures how long the frame took to arrive. Both used to
    /// be dropped at the bridge, which left no way to tell whether a slow
    /// stream was the host's fault or this client's.
    @Test func theHostsOwnTimingSurvivesTheBridge() {
        withPublishedBridge { _, video, _ in
            let submit = SessionCallbacks.video.submitDecodeUnit!
            withDecodeUnit([(BUFFER_TYPE_PICDATA, [0x01])],
                           frameNumber: 3,
                           receiveTimeUs: 1_000_000,
                           enqueueTimeUs: 1_004_000,
                           presentationTimeUs: 900_000,
                           rtpTimestamp: 81_000,
                           hostProcessingLatency: 47) { unit in
                #expect(submit(unit) == DR_OK)
            }
            let timing = video.log.withLock { $0.frames }[0].timing
            // Tenths of a millisecond on the wire, milliseconds here.
            #expect(timing.hostProcessingMilliseconds == 4.7)
            #expect(timing.receptionMilliseconds == 4)
            #expect(timing.rtpTimestamp == 81_000)
        }
    }

    @Test func aPFrameIsPictureDataAlone() {
        withPublishedBridge { _, video, _ in
            let submit = SessionCallbacks.video.submitDecodeUnit!
            withDecodeUnit([(BUFFER_TYPE_PICDATA, [0x01, 0x02, 0x03])], frameNumber: 7) { unit in
                #expect(submit(unit) == DR_OK)
            }
            let frames = video.log.withLock { $0.frames }
            #expect(frames.count == 1)
            #expect(frames[0].buffers == [RecordedBuffer(type: .picture, bytes: [0x01, 0x02, 0x03])])
            #expect(frames[0].timing.frameNumber == 7)
        }
    }

    @Test func aRefusedFrameAsksTheHostForAnIdr() {
        withPublishedBridge { _, video, _ in
            video.log.withLock { $0.acceptsFrames = false }
            let submit = SessionCallbacks.video.submitDecodeUnit!
            withDecodeUnit([(BUFFER_TYPE_PICDATA, [0xFF])]) { unit in
                #expect(submit(unit) == DR_NEED_IDR)
            }
            #expect(video.log.withLock { $0.frames.count } == 1)
        }
    }

    @Test func audioCallbacksReachTheRenderer() {
        withPublishedBridge { _, _, audio in
            let callbacks = SessionCallbacks.audio
            var opus = stereoOpusConfiguration()
            let accepted = withUnsafeMutablePointer(to: &opus) { pointer in
                callbacks.`init`!(AudioConfiguration.stereo.rawConfiguration, pointer, nil, 0)
            }
            #expect(accepted == 0)
            callbacks.start!()

            var sample: [CChar] = [0x11, 0x22, 0x33, 0x44]
            sample.withUnsafeMutableBufferPointer { buffer in
                callbacks.decodeAndPlaySample!(buffer.baseAddress, Int32(buffer.count))
            }

            callbacks.stop!()
            callbacks.cleanup!()

            let log = audio.log.withLock { $0 }
            #expect(log.setups.count == 1)
            #expect(log.setups[0].configuration == .stereo)
            #expect(log.setups[0].opus.sampleRate == 48_000)
            #expect(log.setups[0].opus.channelCount == 2)
            #expect(log.setups[0].opus.streams == 1)
            #expect(log.setups[0].opus.coupledStreams == 1)
            #expect(log.setups[0].opus.samplesPerFrame == 240)
            // Trimmed to the channel count; the C array is always eight wide.
            #expect(log.setups[0].opus.mapping == [0, 1])
            #expect(log.samples == [[0x11, 0x22, 0x33, 0x44]])
            #expect(log.starts == 1)
            #expect(log.stops == 1)
            #expect(log.cleanups == 1)
        }
    }

    @Test func anUnsupportedAudioLayoutFailsSetup() {
        withPublishedBridge { _, _, audio in
            var opus = stereoOpusConfiguration()
            let accepted = withUnsafeMutablePointer(to: &opus) { pointer in
                SessionCallbacks.audio.`init`!(0, pointer, nil, 0)
            }
            #expect(accepted != 0)
            #expect(audio.log.withLock { $0.setups.isEmpty })
        }
    }

    @Test func callbacksAfterTeardownAreNoOps() {
        let video = RecordingVideoRenderer()
        let audio = RecordingAudioRenderer()
        let bridge = SessionBridge(video: video, audio: audio)
        #expect(ActiveSession.adopt(bridge))
        ActiveSession.resign(bridge)

        let videoCallbacks = SessionCallbacks.video
        let audioCallbacks = SessionCallbacks.audio
        let listener = SessionCallbacks.listener

        // Every entry point, in the order the core would call them during a
        // teardown race.
        #expect(videoCallbacks.setup!(VIDEO_FORMAT_H264, 1920, 1080, 60, nil, 0) != 0)
        videoCallbacks.start!()
        videoCallbacks.stop!()
        videoCallbacks.cleanup!()
        withDecodeUnit([(BUFFER_TYPE_PICDATA, [0x01])]) { unit in
            // DR_OK, not DR_NEED_IDR: there is nobody to send an IDR frame to.
            #expect(videoCallbacks.submitDecodeUnit!(unit) == DR_OK)
        }
        audioCallbacks.start!()
        audioCallbacks.stop!()
        audioCallbacks.cleanup!()
        var sample: [CChar] = [0x01]
        sample.withUnsafeMutableBufferPointer { buffer in
            audioCallbacks.decodeAndPlaySample!(buffer.baseAddress, 1)
        }
        // The stream must exist before the callbacks that feed it fire.
        let events = bridge.makeEvents()
        listener.stageStarting!(STAGE_PLATFORM_INIT)
        listener.stageComplete!(STAGE_PLATFORM_INIT)
        listener.stageFailed!(STAGE_PLATFORM_INIT, -1)
        listener.connectionStarted!()
        listener.connectionStatusUpdate!(CONN_STATUS_POOR)
        listener.rumble!(0, 1, 2)
        listener.rumbleTriggers!(0, 3, 4)
        listener.setMotionEventState!(0, UInt8(LI_MOTION_TYPE_GYRO), 120)
        listener.setControllerLED!(0, 5, 6, 7)
        listener.connectionTerminated!(ML_ERROR_NO_VIDEO_TRAFFIC)
        _ = events

        let videoLog = video.log.withLock { $0 }
        #expect(videoLog.setups.isEmpty)
        #expect(videoLog.frames.isEmpty)
        #expect(videoLog.starts == 0 && videoLog.stops == 0 && videoLog.cleanups == 0)
        let audioLog = audio.log.withLock { $0 }
        #expect(audioLog.samples.isEmpty)
        #expect(audioLog.starts == 0 && audioLog.stops == 0 && audioLog.cleanups == 0)
    }

    @Test func aCallbackAfterTheSessionIsDeallocatedTouchesNothing() {
        weak var deallocated: SessionBridge?
        do {
            let bridge = SessionBridge(video: RecordingVideoRenderer(),
                                       audio: RecordingAudioRenderer())
            deallocated = bridge
            #expect(ActiveSession.adopt(bridge))
            ActiveSession.resign(bridge)
        }
        // The published reference was the last one; resigning released it.
        #expect(deallocated == nil)

        // A callback from a core thread that had not noticed yet. This is the
        // use-after-free the lifetime guard exists to prevent.
        withDecodeUnit([(BUFFER_TYPE_PICDATA, [0x01, 0x02])]) { unit in
            #expect(SessionCallbacks.video.submitDecodeUnit!(unit) == DR_OK)
        }
        SessionCallbacks.listener.connectionTerminated!(0)
    }

    @Test func aBridgeCannotBeAdoptedTwice() {
        withPublishedBridge { _, _, _ in
            let other = SessionBridge(video: RecordingVideoRenderer(),
                                      audio: RecordingAudioRenderer())
            #expect(!ActiveSession.adopt(other))
        }
    }

    @Test func eventsArriveInOrder() async {
        let video = RecordingVideoRenderer()
        let audio = RecordingAudioRenderer()
        let bridge = SessionBridge(video: video, audio: audio)
        #expect(ActiveSession.adopt(bridge))
        defer { ActiveSession.resign(bridge) }

        let listener = SessionCallbacks.listener
        // The stream must exist before the callbacks that feed it fire.
        let events = bridge.makeEvents()
        listener.stageStarting!(STAGE_PLATFORM_INIT)
        listener.stageComplete!(STAGE_PLATFORM_INIT)
        listener.stageStarting!(STAGE_RTSP_HANDSHAKE)
        listener.stageComplete!(STAGE_RTSP_HANDSHAKE)
        listener.connectionStarted!()
        listener.connectionStatusUpdate!(CONN_STATUS_POOR)
        listener.connectionTerminated!(ML_ERROR_GRACEFUL_TERMINATION)

        var collected: [SessionEvent] = []
        for await event in events {
            collected.append(event)
            if case .terminated = event { break }
        }

        #expect(collected == [
            .stageStarting(MoonlightCore.stageName(STAGE_PLATFORM_INIT)),
            .stageComplete(MoonlightCore.stageName(STAGE_PLATFORM_INIT)),
            .stageStarting(MoonlightCore.stageName(STAGE_RTSP_HANDSHAKE)),
            .stageComplete(MoonlightCore.stageName(STAGE_RTSP_HANDSHAKE)),
            .connected,
            .statusUpdate(.poorConnection),
            .terminated(.graceful)
        ])
    }

    @Test func cursorSyncCallbackReachesTheSessionEventStream() async {
        let bridge = SessionBridge(video: RecordingVideoRenderer(),
                                   audio: RecordingAudioRenderer())
        #expect(ActiveSession.adopt(bridge))
        defer { ActiveSession.resign(bridge) }

        let events = bridge.makeEvents()
        var raw = LI_CURSOR_SYNC_EVENT()
        raw.kind = CursorSyncPacketKind.position.rawValue
        raw.edge = CursorSyncEdge.none.rawValue
        raw.generation = 7
        raw.sequence = 9
        raw.x = 12_345
        raw.y = 54_321
        withUnsafePointer(to: &raw) { SessionCallbacks.listener.cursorSync!($0) }

        var iterator = events.makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .cursorSync(CursorSyncPacket(kind: .position,
                                                       generation: 7,
                                                       sequence: 9,
                                                       x: 12_345,
                                                       y: 54_321)))
        bridge.shutdown()
    }

    /// The core's silence watchdog reaches the event stream on both edges, and
    /// neither edge is a termination: the session is still running, and a host
    /// that comes back leaves nothing to restart.
    @Test func anInterruptionAndItsRecoveryBothReachTheEventStream() async {
        let bridge = SessionBridge(video: RecordingVideoRenderer(),
                                   audio: RecordingAudioRenderer())
        #expect(ActiveSession.adopt(bridge))
        defer { ActiveSession.resign(bridge) }

        let events = bridge.makeEvents()
        SessionCallbacks.listener.connectionStarted!()
        SessionCallbacks.listener.connectionInterrupted!(true)
        SessionCallbacks.listener.connectionInterrupted!(false)
        SessionCallbacks.listener.connectionTerminated!(ML_ERROR_GRACEFUL_TERMINATION)

        var collected: [SessionEvent] = []
        for await event in events {
            collected.append(event)
            if case .terminated = event { break }
        }
        #expect(collected == [.connected, .interrupted, .resumed, .terminated(.graceful)])
    }

    @Test func aFailedStageIsReportedWithItsName() async {
        let bridge = SessionBridge(video: RecordingVideoRenderer(),
                                   audio: RecordingAudioRenderer())
        #expect(ActiveSession.adopt(bridge))
        defer { ActiveSession.resign(bridge) }

        // The stream must exist before the callbacks that feed it fire.
        let events = bridge.makeEvents()
        SessionCallbacks.listener.stageStarting!(STAGE_CONTROL_STREAM_START)
        SessionCallbacks.listener.stageFailed!(STAGE_CONTROL_STREAM_START, -100)
        SessionCallbacks.listener.connectionTerminated!(ML_ERROR_NO_VIDEO_TRAFFIC)

        var collected: [SessionEvent] = []
        for await event in events {
            collected.append(event)
            if case .terminated = event { break }
        }

        #expect(collected[1] == .stageFailed("control stream establishment", errorCode: -100))
        guard case .terminated(.error(let code, let message)) = collected[2] else {
            Issue.record("expected an error termination, got \(collected[2])")
            return
        }
        #expect(code == ML_ERROR_NO_VIDEO_TRAFFIC)
        // The core knows which ports a given failure implicates.
        #expect(message.contains("UDP 9414"))
    }

    /// The bug that shipped: a session that ran, stopped, and ran again could
    /// not report the second run. One `AsyncStream` per session meant the
    /// first run's cancelled iteration finished it for good, so the core
    /// connected and the UI waited on `connected` forever.
    @Test func asecondRunOnTheSameSessionStillReportsItsEvents() async {
        let bridge = SessionBridge(video: RecordingVideoRenderer(),
                                   audio: RecordingAudioRenderer())
        #expect(ActiveSession.adopt(bridge))
        defer { ActiveSession.resign(bridge) }

        // First run, consumed to completion.
        let first = bridge.makeEvents()
        SessionCallbacks.listener.connectionStarted!()
        SessionCallbacks.listener.connectionTerminated!(ML_ERROR_GRACEFUL_TERMINATION)
        var firstRun: [SessionEvent] = []
        for await event in first {
            firstRun.append(event)
            if case .terminated = event { break }
        }
        #expect(firstRun.contains(.connected))

        // Second run on the same bridge. This is what used to yield nothing.
        let second = bridge.makeEvents()
        SessionCallbacks.listener.connectionStarted!()
        var secondRun: [SessionEvent] = []
        for await event in second {
            secondRun.append(event)
            break
        }
        #expect(secondRun == [.connected])
    }

    /// Cancelling one attempt's iteration must not stop the next attempt from
    /// reporting, which is the exact shape of the shipped bug.
    @Test func cancellingOneAttemptDoesNotSilenceTheNext() async {
        let bridge = SessionBridge(video: RecordingVideoRenderer(),
                                   audio: RecordingAudioRenderer())
        #expect(ActiveSession.adopt(bridge))
        defer { ActiveSession.resign(bridge) }

        let abandoned = bridge.makeEvents()
        let consumer = Task { for await _ in abandoned {} }
        consumer.cancel()
        _ = await consumer.value

        let fresh = bridge.makeEvents()
        SessionCallbacks.listener.connectionStarted!()
        var collected: [SessionEvent] = []
        for await event in fresh {
            collected.append(event)
            break
        }
        #expect(collected == [.connected])
    }

    @Test func terminationIsReportedOnlyOnce() async {
        let bridge = SessionBridge(video: RecordingVideoRenderer(),
                                   audio: RecordingAudioRenderer())
        #expect(ActiveSession.adopt(bridge))
        defer { ActiveSession.resign(bridge) }

        // The stream must exist before the callbacks that feed it fire.
        let events = bridge.makeEvents()
        SessionCallbacks.listener.connectionTerminated!(ML_ERROR_PROTECTED_CONTENT)
        SessionCallbacks.listener.connectionTerminated!(ML_ERROR_GRACEFUL_TERMINATION)
        bridge.report(termination: .graceful)

        var collected: [SessionEvent] = []
        for await event in events {
            collected.append(event)
            if collected.count == 1 { break }
        }
        #expect(collected.count == 1)
        guard case .terminated(.error(let code, _)) = collected[0] else {
            Issue.record("expected the first termination to win, got \(collected[0])")
            return
        }
        #expect(code == ML_ERROR_PROTECTED_CONTENT)
    }

    @Test func onlyOneSessionCanRunAtATime() async throws {
        let held = SessionBridge(video: RecordingVideoRenderer(), audio: RecordingAudioRenderer())
        #expect(ActiveSession.adopt(held))
        defer { ActiveSession.resign(held) }

        let session = StreamSession(video: RecordingVideoRenderer(), audio: RecordingAudioRenderer())
        await #expect(throws: SessionError.self) {
            // Rejected before any C call, so no connection is attempted.
            try await session.start(target: StreamTarget(address: "192.0.2.1",
                                                         appVersion: "7.1.431.0",
                                                         serverCodecModeSupport: 3),
                                    settings: StreamSettings(),
                                    remoteInputKey: .random())
        }
    }

    @Test func aClipPlaysOnALoopUntilItIsStopped() async throws {
        let video = RecordingVideoRenderer()
        let session = StreamSession(video: video, audio: RecordingAudioRenderer())
        let events = session.makeEvents()
        try await session.replay(try clip(frames: 3))
        #expect(await eventually { video.log.withLock { $0.frames.count } >= 7 })
        await #expect(throws: SessionError.self) {
            try await session.replay(try clip(frames: 1))
        }
        await session.stop()

        let log = video.log.withLock { $0 }
        #expect(log.setups == [RecordedVideoSetup(format: .h265Main10, width: 640, height: 360, refreshRate: 240)])
        #expect(log.starts == 1 && log.stops == 1 && log.cleanups == 1)
        #expect(log.frames.prefix(7).map { $0.buffers[0].bytes } == [[1], [2], [3], [1], [2], [3], [1]])
        // A loop is new frames, not the old ones again.
        #expect(log.frames.map(\.timing.frameNumber) == Array(1...log.frames.count))
        #expect(log.frames.allSatisfy { $0.timing.receptionMilliseconds == 0.5 })
        #expect(!ActiveSession.isPublished)
        #expect(HDRMetadata.replayed.withLock { $0 } == nil)

        var seen: [SessionEvent] = []
        for await event in events { seen.append(event) }
        #expect(seen == [.connected, .terminated(.graceful)])
    }

    @Test func aRefusedClipFrameStartsAgainAtTheKeyframe() async throws {
        let video = RecordingVideoRenderer()
        video.log.withLock { $0.acceptsFrames = false }
        let session = StreamSession(video: video, audio: RecordingAudioRenderer())
        try await session.replay(try clip(frames: 3))
        #expect(await eventually { video.log.withLock { $0.frames.count } >= 3 })
        await session.stop()
        #expect(video.log.withLock { $0.frames.allSatisfy { $0.buffers[0].bytes == [1] } })
    }

    @Test func aClipThisMacCannotDecodeLeavesTheSessionReady() async throws {
        let video = RecordingVideoRenderer()
        video.log.withLock { $0.acceptsSetup = false }
        let session = StreamSession(video: video, audio: RecordingAudioRenderer())
        await #expect(throws: StreamClip.ClipError.notPlayable) {
            try await session.replay(try clip(frames: 1))
        }
        #expect(!ActiveSession.isPublished)
        video.log.withLock { $0.acceptsSetup = true }
        try await session.replay(try clip(frames: 1))
        await session.stop()
    }

    private func clip(frames: Int) throws -> StreamClip {
        try StreamClip(
            header: .init(format: VideoFormat.h265Main10.rawValue, width: 640, height: 360,
                          refreshRate: 240,
                          hdrMetadata: .init(masteringDisplay: Data(count: 24)),
                          frames: (1...frames).map { number in
                              .init(timing: VideoFrameTiming(
                                        frameNumber: number, receiveTimeUs: 1_000, enqueueTimeUs: 1_500,
                                        presentationTimeUs: 0, rtpTimestamp: 0,
                                        hostProcessingMilliseconds: 1),
                                    isKeyframe: number == 1,
                                    units: [.init(type: .picture, length: 1)])
                          }),
            payload: Data((1...UInt8(frames)).map { $0 }))
    }

    @Test func aTargetTheCoreWouldRejectFailsBeforeAnyConnection() async {
        let session = StreamSession(video: RecordingVideoRenderer(), audio: RecordingAudioRenderer())

        // serverCodecModeSupport of 0 makes LiStartConnection assert and fail.
        await #expect(throws: SessionError.self) {
            try await session.start(target: StreamTarget(address: "192.0.2.1",
                                                         appVersion: "7.1.431.0",
                                                         serverCodecModeSupport: 0),
                                    settings: StreamSettings(),
                                    remoteInputKey: .random())
        }
        await #expect(throws: SessionError.self) {
            try await session.start(target: StreamTarget(address: "",
                                                         appVersion: "7.1.431.0",
                                                         serverCodecModeSupport: 3),
                                    settings: StreamSettings(),
                                    remoteInputKey: .random())
        }
        await #expect(throws: SessionError.self) {
            try await session.start(target: StreamTarget(address: "192.0.2.1",
                                                         appVersion: "7.1.431.0",
                                                         serverCodecModeSupport: 3),
                                    settings: StreamSettings(packetSize: 0),
                                    remoteInputKey: .random())
        }
        // A rejected start leaves nothing published behind it.
        #expect(!ActiveSession.isPublished)
    }

    @Test func stoppingASessionThatNeverStartedDoesNothing() async {
        let session = StreamSession(video: RecordingVideoRenderer(), audio: RecordingAudioRenderer())
        await session.stop()
        await session.stop()
        #expect(!ActiveSession.isPublished)
    }

    @Test func statisticsAreUnavailableWithoutAConnection() {
        #expect(!ActiveSession.isPublished)
        #expect(StreamSession.estimatedRTT() == nil)
        #expect(StreamSession.pendingVideoFrames() == 0)
    }

    @Test func theCoreAddsItsOwnLaunchQueryParameters() {
        // LiGetLaunchUrlQueryParameters() returns a raw fragment ("&corever=1")
        // that the launch request has to carry for Sunshine to enable the
        // extensions this core build expects.
        let items = StreamSession.coreLaunchQueryItems
        #expect(!items.isEmpty)
        #expect(items.contains { $0.name == "corever" })
        #expect(items.allSatisfy { !$0.name.isEmpty && !$0.name.contains("&") })
    }
}

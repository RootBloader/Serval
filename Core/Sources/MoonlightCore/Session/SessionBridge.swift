import CMoonlight
import CServalLog
import Foundation
import Synchronization

// MARK: - The one session the core may call into

/// Holds the session the C core's callbacks belong to.
///
/// Two of those callbacks, `submitDecodeUnit` and `decodeAndPlaySample`, carry
/// no user-context pointer, so there is nowhere to hang a session reference
/// except a global. That is not a limitation worth fighting: the core keeps
/// its state in file-scope statics and supports exactly one connection per
/// process, so a second live session could not work regardless.
///
/// ### Why a lock and not a raw pointer
///
/// A callback can arrive on a core thread at the same instant another thread
/// is tearing the session down. With a bare pointer there is no way to read it
/// and retain the object atomically, which is the exact shape of a
/// use-after-free. The mutex closes that window: ``current()`` takes the lock,
/// takes a strong reference, and drops the lock, so whatever the caller does
/// next happens on an object that cannot be deallocated underneath it. A
/// callback that arrives after ``resign(_:)`` finds nil and returns without
/// touching anything.
///
/// The cost is one uncontended lock acquisition and one retain per frame,
/// tens of nanoseconds against a 16 ms frame budget. The correctness is worth
/// more than that.
enum ActiveSession {
    private static let session = Mutex<SessionBridge?>(nil)

    /// Publishes `bridge` as the callback target. Returns false when another
    /// session already holds the slot, which is the process-wide
    /// one-connection-at-a-time rule being enforced.
    static func adopt(_ bridge: SessionBridge) -> Bool {
        session.withLock { slot in
            guard slot == nil else { return false }
            slot = bridge
            return true
        }
    }

    /// Withdraws `bridge`, if it is still the published one. Safe to call
    /// twice, and safe to call for a session that never adopted.
    static func resign(_ bridge: SessionBridge) {
        session.withLock { slot in
            if slot === bridge { slot = nil }
        }
    }

    /// The session callbacks should be routed to, retained for the caller's
    /// use. Nil once the session has been withdrawn.
    static func current() -> SessionBridge? {
        session.withLock { $0 }
    }

    /// Whether a connection is published. The `Li*` statistics functions are
    /// only meaningful between start and stop, so their wrappers check this.
    static var isPublished: Bool {
        session.withLock { $0 != nil }
    }
}

// MARK: - Bridge

/// The object the C core's callbacks land on: it owns the renderers, the event
/// stream, and the connection's lifecycle.
///
/// ``StreamSession`` is a thin public face over this. The split exists because
/// the core's termination callback has to be able to tear the connection down
/// on its own, without a reference to whatever the app is holding.
///
/// ### Threading
///
/// Three kinds of thread touch this object:
///
/// - The serial queue, which is the only place `LiStartConnection` and
///   `LiStopConnection` run. The C core documents both as not thread-safe;
///   serialising them is what makes that safe, and running them off the
///   caller's actor is what keeps a blocking connect from stalling the UI.
/// - The core's own threads, which call the renderer methods and the listener
///   callbacks. Those paths take no locks except ``ActiveSession``'s and
///   never hop actors. See ``VideoRenderer`` for why.
/// - Whatever called `start`/`stop`, for the state transitions.
///
/// Everything mutable is behind one mutex.
final class SessionBridge: Sendable {
    enum Phase {
        case idle
        case starting
        case running
        case stopping
    }

    private struct State {
        var phase: Phase = .idle
        /// The last stage the core reported as failed. `LiStartConnection`
        /// returns a bare error code, and the stage that produced it only ever
        /// arrives through the callback, so it is recorded when it lands.
        var failedStage: Int32?
        var failureCode: Int32?
        /// A session reports termination once, whoever notices first.
        var terminationReported = false
    }

    let video: any VideoRenderer
    let audio: any AudioRenderer
    let controllerInput: ControllerInputManager
    /// The continuation for the run currently being observed, if any.
    ///
    /// One per connection attempt rather than one per session. An
    /// `AsyncStream` is single-consumer and ends for good once its iteration
    /// is cancelled or the continuation is finished, so a session that reused
    /// one stream across attempts would connect perfectly on the second try
    /// and never be able to say so: the events would be yielded into a
    /// finished continuation and the caller would wait on `connected` forever.
    private let sink = Mutex<AsyncStream<SessionEvent>.Continuation?>(nil)
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.rootbloader.serval.stream-session")
    private let recorder = StreamClipRecorder()
    /// The clip playing in place of a connection, if one is.
    private let player = Mutex<StreamClipPlayer?>(nil)
    /// What the core last set the renderer up for.
    private let negotiated = Mutex<(format: VideoFormat, width: Int, height: Int, refreshRate: Int)?>(nil)

    init(video: any VideoRenderer,
         audio: any AudioRenderer,
         controllerInput: ControllerInputManager = ControllerInputManager(
            source: GameControllerSource(),
            sink: MoonlightControllerEventSink())) {
        self.video = video
        self.audio = audio
        self.controllerInput = controllerInput
    }

    /// A fresh event stream for the attempt about to start.
    ///
    /// Call immediately before ``start``; the previous attempt's stream is
    /// finished so whoever was iterating it stops cleanly.
    func makeEvents() -> AsyncStream<SessionEvent> {
        let (stream, continuation) = AsyncStream<SessionEvent>.makeStream()
        let previous = sink.withLock { slot -> AsyncStream<SessionEvent>.Continuation? in
            let previous = slot
            slot = continuation
            return previous
        }
        previous?.finish()
        return stream
    }

    // MARK: - Lifecycle

    func start(target: StreamTarget,
               settings: StreamSettings,
               remoteInputKey: RemoteInputKey) async throws {
        try target.validate()
        try settings.validate()
        try remoteInputKey.validate()

        // Drain the serial queue before judging whether anything is running.
        //
        // Teardown runs on this queue, and it is reached from three directions:
        // the core's termination callback, an explicit stop, and the tail of a
        // failed start. All three are asynchronous, so a user who reconnects
        // promptly arrives while the phase is still `.stopping` and gets told
        // a session is already running, which is both wrong and unactionable.
        // Waiting here costs nothing when the queue is empty and is exactly
        // the wait the user would otherwise have to guess at.
        await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
            queue.async { resume.resume() }
        }

        try state.withLock { state in
            guard state.phase == .idle else { throw SessionError.alreadyRunning }
            state.phase = .starting
            state.failedStage = nil
            state.failureCode = nil
            state.terminationReported = false
        }

        guard ActiveSession.adopt(self) else {
            // Another StreamSession in this process holds the core.
            state.withLock { $0.phase = .idle }
            throw SessionError.alreadyRunning
        }

        ServalCoreLog.install()
        let result: Int32 = await withCheckedContinuation { resume in
            queue.async { [self] in
                let result = startConnection(target: target,
                                             settings: settings,
                                             remoteInputKey: remoteInputKey)
                // The C input functions are usable only after the connection
                // has completed. Starting here also serializes this against a
                // teardown queued by a stop that interrupted LiStartConnection.
                if result == 0 {
                    controllerInput.start()
                }
                resume.resume(returning: result)
            }
        }

        if result == 0 {
            // A stop() that raced the tail of the connect already moved us on;
            // it owns the phase from here.
            state.withLock { state in
                if state.phase == .starting { state.phase = .running }
            }
            return
        }

        // The core reports connectionTerminated for most failures *before*
        // LiStartConnection returns, and that callback claims a teardown and
        // queues it. Two things follow, and both have bitten a real session:
        //
        // Waiting for the queue to drain fixes both. It cannot deadlock: this
        // runs after LiStartConnection has already returned, so the only work
        // left on the queue is that teardown.
        //
        //  1. The phase is `.stopping`, not `.starting`, so a naive reset
        //     leaves it stuck and every retry throws `alreadyRunning`.
        //  2. That queued LiStopConnection would otherwise land *after* a
        //     retry had started a new connection, and stop that one instead.
        await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
            queue.async { resume.resume() }
        }

        // LiStartConnection undoes its own work before returning non-zero, so
        // there is nothing left to stop, only to unpublish.
        ActiveSession.resign(self)
        let failure = state.withLock { state -> (stage: Int32, code: Int32) in
            // Unconditional: whether the teardown path or this one got here
            // first, a start that failed leaves nothing running.
            state.phase = .idle
            return (state.failedStage ?? STAGE_NONE, state.failureCode ?? result)
        }
        report(termination: .error(code: failure.code,
                                   message: SessionTermination.message(stage: failure.stage,
                                                                       code: failure.code)))
        throw SessionError.startFailed(stage: ConnectionStage.name(failure.stage),
                                       code: failure.code)
    }

    /// Plays `clip` through the renderer in place of a connection, until
    /// ``stop()``. Nothing is sent anywhere & there's no audio.
    func replay(_ clip: StreamClip) async throws {
        // A teardown still on the queue holds the phase, as in ``start``.
        await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
            queue.async { resume.resume() }
        }
        try state.withLock { state in
            guard state.phase == .idle else { throw SessionError.alreadyRunning }
            state.phase = .starting
            state.terminationReported = false
        }
        let result = await withCheckedContinuation { resume in
            queue.async { [self] in
                resume.resume(returning: Result { try startReplay(clip) })
            }
        }
        try result.get()
    }

    /// Runs on the serial queue, so a stop that lands meanwhile tears it down
    /// afterwards.
    private func startReplay(_ clip: StreamClip) throws {
        // Published for the same reason a connection is: one at a time.
        guard ActiveSession.adopt(self) else {
            state.withLock { $0.phase = .idle }
            throw SessionError.alreadyRunning
        }
        HDRMetadata.replayed.withLock { $0 = clip.header.hdrMetadata }
        guard video.setup(format: clip.format, width: clip.width, height: clip.height,
                          refreshRate: clip.framesPerSecond) else {
            HDRMetadata.replayed.withLock { $0 = nil }
            ActiveSession.resign(self)
            state.withLock { $0.phase = .idle }
            throw StreamClip.ClipError.notPlayable
        }
        video.start()
        let player = StreamClipPlayer(clip: clip) { [video] in video.submit(units: $0, timing: $1) }
        self.player.withLock { $0 = player }
        state.withLock { state in
            if state.phase == .starting { state.phase = .running }
        }
        emit(.connected)
        player.start()
    }

    /// Saves the next `seconds` of the running stream's frames.
    func recordClip(seconds: Int, bitrateKbps: Int) async throws -> StreamClip {
        guard state.withLock({ $0.phase == .running }), player.withLock({ $0 == nil }),
              let negotiated = negotiated.withLock({ $0 }) else {
            throw StreamClip.ClipError.nothingRecorded
        }
        let captured = try await recorder.capture(
            seconds: seconds, bitrateKbps: bitrateKbps,
            framesPerSecond: negotiated.refreshRate) { LiRequestIdrFrame() }
        return try StreamClip(
            header: .init(format: negotiated.format.rawValue,
                          width: negotiated.width, height: negotiated.height,
                          refreshRate: negotiated.refreshRate,
                          hdrMetadata: HDRMetadata.current(),
                          frames: captured.frames),
            payload: captured.payload)
    }

    func stop() async {
        let queue = self.queue
        guard claimTeardown() else {
            // The phase is already `.idle`: nothing was started, or a teardown
            // has set `.idle` and is still on the queue reporting and
            // finishing the events. A teardown that has not got that far leaves
            // `.stopping`, and that claim succeeds. Returning at once from the
            // second case let a reconnect call `makeEvents()` before the old
            // run's `finishEvents()`, which then finished the new run's stream.
            // The queue is serial, so a block queued now runs after that
            // teardown. It cannot deadlock: `.idle` means no `LiStartConnection`
            // is on the queue, and this await holds no thread.
            await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
                queue.async { resume.resume() }
            }
            return
        }
        await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                tearDown()
                resume.resume()
            }
        }
    }

    /// Teardown for an owner that is going away and cannot await. The stream
    /// finishes once the connection is down, so a consumer still iterating it
    /// sees the termination event before the end.
    func shutdown() {
        guard claimTeardown() else {
            finishEvents()
            return
        }
        queue.async { [self] in
            tearDown()
            finishEvents()
        }
    }

    private func finishEvents() {
        sink.withLock { slot -> AsyncStream<SessionEvent>.Continuation? in
            let current = slot
            slot = nil
            return current
        }?.finish()
    }

    /// Moves to `.stopping` and returns whether this caller should run the
    /// teardown. Interrupting here rather than inside the queued block is
    /// deliberate: a `LiStartConnection` still blocking the queue would
    /// otherwise hold the teardown behind it for the full connect timeout.
    private func claimTeardown() -> Bool {
        let claimed = state.withLock { state -> Bool in
            guard state.phase != .idle else { return false }
            state.phase = .stopping
            return true
        }
        if claimed, player.withLock({ $0 == nil }) {
            LiInterruptConnection()
        }
        return claimed
    }

    /// Runs only on the serial queue, which is what keeps `LiStopConnection`
    /// from overlapping a `LiStartConnection`.
    private func tearDown() {
        let player = self.player.withLock { player in
            defer { player = nil }
            return player
        }
        if let player {
            // A clip has no connection to stop, only its thread & the
            // renderer the core would otherwise have torn down.
            player.stop()
            video.stop()
            video.cleanup()
            HDRMetadata.replayed.withLock { $0 = nil }
        } else {
            // Quiesce input before the C core starts dismantling its input
            // stream. stop() waits for an in-flight manager event, then
            // detaches every GameController handler. Core feedback that races
            // teardown observes an empty slot map and is a no-op.
            controllerInput.stop()
            LiStopConnection()
        }
        // Unpublish only after the core has joined its threads, so a callback
        // in flight during teardown still finds a live object.
        ActiveSession.resign(self)
        state.withLock { $0.phase = .idle }
        report(termination: .graceful)
        // `.terminated` is the last element on every path, not just on deinit.
        // Without this a consumer that simply iterates to completion, which is
        // what the API invites, waits forever after the connection is down.
        finishEvents()
    }

    // MARK: - Events

    func emit(_ event: SessionEvent) {
        sink.withLock { $0 }?.yield(event)
    }

    /// Yields `.terminated` at most once per run.
    func report(termination: SessionTermination) {
        let isFirst = state.withLock { state -> Bool in
            defer { state.terminationReported = true }
            return !state.terminationReported
        }
        if isFirst {
            sink.withLock { $0 }?.yield(.terminated(termination))
        }
    }

    // MARK: - Called on the core's threads

    func stageStarting(_ stage: Int32) {
        emit(.stageStarting(ConnectionStage.name(stage)))
    }

    func stageComplete(_ stage: Int32) {
        emit(.stageComplete(ConnectionStage.name(stage)))
    }

    func stageFailed(_ stage: Int32, errorCode: Int32) {
        state.withLock { state in
            state.failedStage = stage
            state.failureCode = errorCode
        }
        emit(.stageFailed(ConnectionStage.name(stage), errorCode: errorCode))
    }

    func connectionStarted() {
        emit(.connected)
    }

    /// The connection died after establishment. The core runs this on a thread
    /// spawned for the purpose so that clients can tear down from inside it,
    /// which is exactly what happens here: the core has stopped nothing at
    /// this point, and without a `LiStopConnection` its threads and sockets
    /// stay up. Doing it here rather than waiting for the app to call `stop()`
    /// means a dropped connection cleans itself up.
    func connectionTerminated(errorCode: Int32) {
        report(termination: SessionTermination(errorCode: errorCode))
        guard claimTeardown() else { return }
        queue.async { [self] in tearDown() }
    }

    func connectionStatusUpdate(_ status: Int32) {
        emit(.statusUpdate(SessionStatus(rawValue: status)))
    }

    /// The core's silence watchdog, both edges. Nothing is torn down here: the
    /// connection is still live as far as the core is concerned, and this is
    /// only the fact that the host has gone quiet, published early enough for
    /// the window to say so while the peer timeout is still running.
    func connectionInterrupted(_ interrupted: Bool) {
        emit(interrupted ? .interrupted : .resumed)
    }

    func cursorSync(_ event: LI_CURSOR_SYNC_EVENT) {
        guard let kind = CursorSyncPacketKind(rawValue: event.kind),
              let edge = CursorSyncEdge(rawValue: event.edge) else { return }
        emit(.cursorSync(CursorSyncPacket(kind: kind,
                                          flags: event.flags,
                                          edge: edge,
                                          generation: event.generation,
                                          sequence: event.sequence,
                                          x: event.x,
                                          y: event.y)))
    }

    @discardableResult
    func sendCursorSync(_ packet: CursorSyncPacket) -> Int32 {
        LiSendCursorSyncEvent(packet.kind.rawValue,
                              packet.flags,
                              packet.edge.rawValue,
                              packet.generation,
                              packet.sequence,
                              packet.x,
                              packet.y)
    }

    /// Hands one Opus packet of microphone audio to the core, which puts it on
    /// the audio socket.
    ///
    /// Called from the microphone's encode thread. The core takes its own lock
    /// and copies the bytes before returning, so `packet` does not have to
    /// outlive the call.
    @discardableResult
    func sendMicrophonePacket(_ packet: UnsafeRawBufferPointer) -> Int32 {
        guard let base = packet.baseAddress, !packet.isEmpty else { return -1 }
        return LiSendMicrophonePacket(base, Int32(packet.count))
    }

    func setupVideo(format: Int32, width: Int32, height: Int32, refreshRate: Int32) -> Int32 {
        let negotiated = VideoFormat(rawValue: format)
        // What the core settled on, which is the one thing no client-side
        // record held before: the request can be dropped for a format this
        // Mac cannot decode, and every log looked the same either way. Colour
        // range rides along because it is the other half of reading a capture
        // back, and it is currently a constant rather than a negotiation.
        ServalLog.event(.videoNegotiated,
            "video negotiated \(negotiated.name), "
            + "\(width)x\(height)@\(refreshRate), limited range")
        let accepted = video.setup(format: negotiated,
                                   width: Int(width),
                                   height: Int(height),
                                   refreshRate: Int(refreshRate))
        self.negotiated.withLock {
            $0 = (negotiated, Int(width), Int(height), Int(refreshRate))
        }
        return accepted ? 0 : -1
    }

    /// One frame, on the core's video thread. No lock beyond the one
    /// ``ActiveSession`` already took, no allocation past the buffer list, and
    /// no way back to an actor: see ``VideoRenderer``.
    func submit(_ unit: PDECODE_UNIT) -> Int32 {
        let decodeUnit = unit.pointee

        var buffers: [VideoBuffer] = []
        // An IDR frame is at most VPS + SPS + PPS + picture data; a P-frame is
        // one entry. Reserving the common maximum keeps this to one allocation.
        buffers.reserveCapacity(4)
        var entry = decodeUnit.bufferList
        while let current = entry {
            let buffer = current.pointee
            if let data = buffer.data, buffer.length > 0 {
                buffers.append(VideoBuffer(
                    type: VideoBufferType(rawValue: buffer.bufferType),
                    bytes: UnsafeRawBufferPointer(start: data, count: Int(buffer.length))))
            }
            entry = buffer.next
        }

        // Everything the core measured, passed through unrounded.
        //
        // Whole milliseconds are not enough. They lose the host's own
        // capture-and-encode time, which is the only way to tell whether a slow
        // stream is the PC's fault or this Mac's, and they quantise a 16.667 ms
        // frame interval to alternating 16 and 17 ms. Limelight.h says outright
        // to use rtpTimestamp at 90 kHz for exactly this, three lines above the
        // field.
        let timing = VideoFrameTiming(
            frameNumber: Int(decodeUnit.frameNumber),
            receiveTimeUs: decodeUnit.receiveTimeUs,
            enqueueTimeUs: decodeUnit.enqueueTimeUs,
            presentationTimeUs: decodeUnit.presentationTimeUs,
            rtpTimestamp: decodeUnit.rtpTimestamp,
            hostProcessingMilliseconds: Double(decodeUnit.frameHostProcessingLatency) / 10,
            // The host's per-frame colour signalling, carried through to the
            // renderer so it can tag the decoded buffer and drive HDR.
            hdrActive: decodeUnit.hdrActive,
            colorSpaceCode: decodeUnit.colorspace)
        let accepted = video.submit(units: buffers, timing: timing)
        recorder.record(units: buffers, timing: timing,
                        isKeyframe: decodeUnit.frameType == FRAME_TYPE_IDR, accepted: accepted)
        return accepted ? DR_OK : DR_NEED_IDR
    }

    func setupAudio(configuration: Int32, opus: OPUS_MULTISTREAM_CONFIGURATION) -> Int32 {
        guard let layout = AudioConfiguration(rawConfiguration: configuration) else {
            emit(.log("The host negotiated an unsupported audio configuration (\(configuration))."))
            return -1
        }
        return audio.setup(configuration: layout, opus: OpusStreamConfiguration(opus)) ? 0 : -1
    }

    /// One Opus packet, on the core's audio thread. Same rules as ``submit(_:)``.
    func play(sample: UnsafeMutablePointer<CChar>, length: Int32) {
        audio.play(sample: UnsafeRawBufferPointer(start: sample, count: Int(length)))
    }

    func concealLostPacket() {
        audio.concealLostPacket()
    }
}

// MARK: - Connecting

/// Builds the C structs and makes the blocking call. Runs on the session's
/// serial queue, never anywhere else.
///
/// Every string handed to `SERVER_INFORMATION` stays alive for the whole call
/// through nested `withCString` scopes. The core copies the address but reads
/// the version and session URL straight off this struct during the RTSP
/// handshake, so a pointer that dies when this function's arguments do would
/// be read after free.
private func startConnection(target: StreamTarget,
                             settings: StreamSettings,
                             remoteInputKey: RemoteInputKey) -> Int32 {
    var configuration = settings.streamConfiguration(remoteInputKey: remoteInputKey)
    var videoCallbacks = SessionCallbacks.video
    var audioCallbacks = SessionCallbacks.audio
    var listenerCallbacks = SessionCallbacks.listener

    return target.address.withCString { address in
        target.appVersion.withCString { appVersion in
            withOptionalCString(target.gfeVersion) { gfeVersion in
                withOptionalCString(target.rtspSessionUrl) { rtspSessionUrl in
                    var information = SERVER_INFORMATION()
                    LiInitializeServerInformation(&information)
                    information.address = address
                    information.serverInfoAppVersion = appVersion
                    information.serverInfoGfeVersion = gfeVersion
                    information.rtspSessionUrl = rtspSessionUrl
                    information.serverCodecModeSupport =
                        Int32(truncatingIfNeeded: target.serverCodecModeSupport)

                    // The renderer contexts are nil on purpose. Two of the
                    // callbacks below get no context pointer at all, so
                    // routing the other four through one would leave the
                    // session lookup inconsistent for no gain.
                    return LiStartConnection(&information,
                                             &configuration,
                                             &listenerCallbacks,
                                             &videoCallbacks,
                                             &audioCallbacks,
                                             nil, 0,
                                             nil, 0)
                }
            }
        }
    }
}

private func withOptionalCString<Result>(_ string: String?,
                                         _ body: (UnsafePointer<CChar>?) -> Result) -> Result {
    guard let string else { return body(nil) }
    return string.withCString { body($0) }
}

// MARK: - Stage names

enum ConnectionStage {
    /// `LiGetStageName` indexes a fixed table with no bounds check. The core
    /// only ever passes values it defined, but this is called with whatever
    /// arrives on a C callback, so the range is checked here rather than
    /// trusted.
    static func name(_ stage: Int32) -> String {
        guard stage >= STAGE_NONE, stage < STAGE_MAX else {
            return "unknown stage \(stage)"
        }
        return MoonlightCore.stageName(stage)
    }
}

// MARK: - C entry points

/// The function pointers handed to `LiStartConnection`.
///
/// Each one looks the session up in ``ActiveSession`` and returns a harmless
/// value if there is none. That is what makes a callback arriving after
/// teardown a no-op instead of a crash.
enum SessionCallbacks {
    static var video: DECODER_RENDERER_CALLBACKS {
        var callbacks = DECODER_RENDERER_CALLBACKS()
        LiInitializeVideoCallbacks(&callbacks)
        callbacks.setup = decoderSetup
        callbacks.start = decoderStart
        callbacks.stop = decoderStop
        callbacks.cleanup = decoderCleanup
        callbacks.submitDecodeUnit = decoderSubmitDecodeUnit
        // CAPABILITY_DIRECT_SUBMIT: frames are handed over on the core's
        // receive thread, with no queue in between. Without it the core's
        // decode-unit queue held 9 to 11 frames at the 95th percentile under
        // fast panning, 40 ms of standing latency felt as aim lag that drained
        // only when the mouse stopped. Direct submit is safe because the
        // renderer decodes asynchronously: `submit` builds the sample and hands
        // it to VideoToolbox without waiting, so the receive thread is never
        // blocked on a decode, and `DecodeBacklog` turns a pipeline that stops
        // draining into an IDR request rather than absorbing it.
        // LiGetPendingVideoFrames reads zero under direct submit; the
        // renderer's own in-flight gauge replaces it on the stats overlay.
        //
        // The reference-frame-invalidation flags cover the three codecs the
        // renderer decodes; the core applies whichever matches the negotiated
        // format (Misc.c). What they change: when the DEPACKETIZER
        // loses a frame to the network, recovery becomes a request that the
        // host encode its next frame without referencing the lost range, a
        // partial refresh instead of a full IDR (notifyFrameLost,
        // queueFrameInvalidationTuple). The decoder never sees a frame that
        // references the hole: while the invalidation is pending the
        // depacketizer drops every complete frame, widening the invalidated
        // range with each one, until Sunshine's frame header marks one as
        // IDR, intra-refresh, or post-invalidation P (frame types 2, 4, 5;
        // processRtpPayloadLocked). What the recovery frame
        // references is therefore frames VideoToolbox has already decoded,
        // and any frame VideoToolbox itself fails on still returns
        // DR_NEED_IDR, which the core turns into a full IDR request and a
        // flush of pending invalidations no matter what these flags say
        // (LiCompleteVideoFrame, LiRequestIdrFrame). The renderer's
        // DR_NEED_IDR paths, the `DecodeBacklog` refusal and the
        // decode-fail path, keep that meaning; converting them to
        // reported-range invalidation would need a promise about which
        // frames the decoder still references that VideoToolbox's
        // asynchronous pipeline cannot make.
        //
        // Advertising RFI also flips the SDP maxNumReferenceFrames request
        // from 1 to unrestricted (SdpGenerator.c), so the host may
        // encode against the codec's full reference set. That is safe here
        // because the bitstream is submitted unpatched, as Limelight.h
        // requires for RFI, and decode runs without temporal processing, so
        // the output callback fires per frame in decode order whatever the
        // DPB size.
        callbacks.capabilities = CAPABILITY_DIRECT_SUBMIT
            | CAPABILITY_REFERENCE_FRAME_INVALIDATION_AVC
            | CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC
            | CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1
        return callbacks
    }

    static var audio: AUDIO_RENDERER_CALLBACKS {
        var callbacks = AUDIO_RENDERER_CALLBACKS()
        LiInitializeAudioCallbacks(&callbacks)
        callbacks.`init` = audioInit
        callbacks.start = audioStart
        callbacks.stop = audioStop
        callbacks.cleanup = audioCleanup
        callbacks.decodeAndPlaySample = audioDecodeAndPlaySample
        // Audio keeps the core's own decoder thread: its Opus decode blocks by
        // design and the video side's reason for direct submit (a measured
        // standing queue) has no audio counterpart.
        // CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION is also left off, which
        // holds the host to the 5 ms packets every renderer can size a buffer
        // for; turning it on needs a renderer that reads samplesPerFrame
        // instead of assuming 240.
        callbacks.capabilities = 0
        return callbacks
    }

    static var listener: CONNECTION_LISTENER_CALLBACKS {
        var callbacks = CONNECTION_LISTENER_CALLBACKS()
        LiInitializeConnectionCallbacks(&callbacks)
        callbacks.stageStarting = listenerStageStarting
        callbacks.stageComplete = listenerStageComplete
        callbacks.stageFailed = listenerStageFailed
        callbacks.connectionStarted = listenerConnectionStarted
        callbacks.connectionTerminated = listenerConnectionTerminated
        callbacks.connectionStatusUpdate = listenerConnectionStatusUpdate
        // A Serval-local core callback: the control stream going quiet, and
        // going live again. The stock core says nothing between a host falling
        // off the network and its peer timeout expiring five seconds later,
        // which is five seconds of frozen picture with no word for it.
        callbacks.connectionInterrupted = listenerConnectionInterrupted
        callbacks.rumble = listenerRumble
        callbacks.rumbleTriggers = listenerRumbleTriggers
        callbacks.setMotionEventState = listenerSetMotionEventState
        callbacks.setControllerLED = listenerSetControllerLED
        // The host announces its HDR mode over the control stream (opcode
        // 0x010e). This is the one instant its HDR mastering metadata is
        // race-free to read; the video renderer refreshes on it instead of
        // guessing from the video signal, which was reading the metadata
        // mid-transition and blowing the picture out. Stock Sunshine-family
        // protocol, so this benefits every host Serval talks to.
        callbacks.setHdrMode = listenerSetHdrMode
        callbacks.cursorSync = listenerCursorSync
        // GameController cannot reproduce the host's raw ten-byte DualSense
        // adaptive-trigger payload, so setAdaptiveTriggers remains unset.
        return callbacks
    }
}

private func decoderSetup(_ format: Int32,
                          _ width: Int32,
                          _ height: Int32,
                          _ refreshRate: Int32,
                          _ context: UnsafeMutableRawPointer?,
                          _ flags: Int32) -> Int32 {
    guard let session = ActiveSession.current() else { return -1 }
    return session.setupVideo(format: format, width: width, height: height, refreshRate: refreshRate)
}

private func decoderStart() {
    ActiveSession.current()?.video.start()
}

private func decoderStop() {
    ActiveSession.current()?.video.stop()
}

private func decoderCleanup() {
    ActiveSession.current()?.video.cleanup()
}

private func decoderSubmitDecodeUnit(_ decodeUnit: PDECODE_UNIT?) -> Int32 {
    guard let decodeUnit, let session = ActiveSession.current() else { return DR_OK }
    return session.submit(decodeUnit)
}

private func audioInit(_ configuration: Int32,
                       _ opusConfiguration: UnsafeMutablePointer<OPUS_MULTISTREAM_CONFIGURATION>?,
                       _ context: UnsafeMutableRawPointer?,
                       _ flags: Int32) -> Int32 {
    guard let session = ActiveSession.current(), let opus = opusConfiguration?.pointee else {
        return -1
    }
    return session.setupAudio(configuration: configuration, opus: opus)
}

private func audioStart() {
    ActiveSession.current()?.audio.start()
}

private func audioStop() {
    ActiveSession.current()?.audio.stop()
}

private func audioCleanup() {
    ActiveSession.current()?.audio.cleanup()
}

private func audioDecodeAndPlaySample(_ sample: UnsafeMutablePointer<CChar>?, _ length: Int32) {
    guard let session = ActiveSession.current() else { return }
    // A NULL buffer is not a malformed call: AudioStream.c sends one for every
    // packet that never arrived, which is how libopus is asked to conceal the
    // gap. Dropping it here would turn every lost packet into an unannounced
    // discontinuity that the renderer could not even count.
    guard let sample, length > 0 else {
        session.concealLostPacket()
        return
    }
    session.play(sample: sample, length: length)
}

private func listenerStageStarting(_ stage: Int32) {
    ActiveSession.current()?.stageStarting(stage)
}

private func listenerStageComplete(_ stage: Int32) {
    ActiveSession.current()?.stageComplete(stage)
}

private func listenerStageFailed(_ stage: Int32, _ errorCode: Int32) {
    ActiveSession.current()?.stageFailed(stage, errorCode: errorCode)
}

private func listenerConnectionStarted() {
    ActiveSession.current()?.connectionStarted()
}

private func listenerConnectionTerminated(_ errorCode: Int32) {
    ActiveSession.current()?.connectionTerminated(errorCode: errorCode)
}

private func listenerConnectionStatusUpdate(_ status: Int32) {
    ActiveSession.current()?.connectionStatusUpdate(status)
}

private func listenerConnectionInterrupted(_ interrupted: Bool) {
    ActiveSession.current()?.connectionInterrupted(interrupted)
}

private func listenerCursorSync(_ event: UnsafePointer<LI_CURSOR_SYNC_EVENT>?) {
    guard let event else { return }
    ActiveSession.current()?.cursorSync(event.pointee)
}

private func listenerRumble(_ controllerNumber: UInt16,
                            _ lowFrequencyMotor: UInt16,
                            _ highFrequencyMotor: UInt16) {
    ActiveSession.current()?.controllerInput.rumble(
        slot: controllerNumber,
        lowFrequency: lowFrequencyMotor,
        highFrequency: highFrequencyMotor)
}

private func listenerRumbleTriggers(_ controllerNumber: UInt16,
                                    _ leftTriggerMotor: UInt16,
                                    _ rightTriggerMotor: UInt16) {
    ActiveSession.current()?.controllerInput.rumbleTriggers(
        slot: controllerNumber,
        left: leftTriggerMotor,
        right: rightTriggerMotor)
}

private func listenerSetMotionEventState(_ controllerNumber: UInt16,
                                         _ motionType: UInt8,
                                         _ reportRateHz: UInt16) {
    guard let type = ControllerMotionType(rawValue: motionType) else { return }
    ActiveSession.current()?.controllerInput.requestMotion(
        slot: controllerNumber,
        type: type,
        reportRateHz: reportRateHz)
}

private func listenerSetHdrMode(_ hdrEnabled: Bool) {
    // The bool is not consumed: whether HDR just turned on or off, the frames
    // carry their own per-frame colour signal, and all this needs to do is
    // tell the renderer that now is the race-free moment to refresh the host
    // mastering metadata. `LiGetHdrMetadata` reads the value the host has just
    // published, so no argument needs to travel with the signal.
    ActiveSession.current()?.video.hdrModeDidChange()
}

private func listenerSetControllerLED(_ controllerNumber: UInt16,
                                      _ red: UInt8,
                                      _ green: UInt8,
                                      _ blue: UInt8) {
    ActiveSession.current()?.controllerInput.setLED(
        slot: controllerNumber,
        red: red,
        green: green,
        blue: blue)
}

// MARK: - The core's own log

/// Routes moonlight-common-c's log lines into the session log.
///
/// Installed at the start of each connection and left in place. The core
/// writes from several of its own threads, including ones with real-time
/// deadlines, so the sink does the least it can: the write is enqueued, not
/// performed here, so those threads never touch the disk.
///
/// Session scope, and therefore never mirrored to the unified log. It used to go
/// to both, which put every core line in the file twice once the session log
/// existed, and put the highest-volume lines Serval produces into a system
/// resource shared with every other process on the Mac.
public enum ServalCoreLog {
    /// The core's account of what it is doing: every RTSP request and reply,
    /// the negotiated parameters, and the reason a stage failed. Without a
    /// callback the core prints all of it to stdout, and a stream that will not
    /// start then reports one bare error code. ``ServalLogMessage`` is a C shim
    /// because the callback is variadic and Swift cannot implement one.
    ///
    /// Set once per process: Limelight.h forbids setting it while any other
    /// call into the core is running, and it never changes.
    private static let callbackInstalled: Void =
        LiSetLoggingCallback(ServalLogMessageFunction())

    static func install() {
        _ = callbackInstalled
        CoreLogDiagnostics.reset()
        ServalLogResetRecoveryCounters()
        ServalLogSetSink(coreLogSink)
        ServalLog.event(.coreAttached, "core log attached")
    }

    /// Advanced Profiling keeps stage bookkeeping and port lines; otherwise
    /// they're dropped in C before they are formatted. Per-frame loss recovery
    /// is never logged: ``recoveryCounters`` stands in for it.
    public static func setVerbose(_ verbose: Bool) {
        ServalLogSetVerbose(verbose)
    }

    /// Cumulative loss-recovery counts for the current connection.
    public static var recoveryCounters: (unrecoverableFrames: Int, frameInvalidations: Int,
                                         keyframeRequests: Int) {
        var unrecoverable: UInt32 = 0
        var invalidations: UInt32 = 0
        var keyframes: UInt32 = 0
        ServalLogRecoveryCounters(&unrecoverable, &invalidations, &keyframes)
        return (Int(unrecoverable), Int(invalidations), Int(keyframes))
    }

    fileprivate static func write(_ message: String) {
        // The core's account is the only explanation of why a stream died, and
        // it belongs to the stream that produced it.
        CoreLogDiagnostics.count(message)
        ServalLog.event(.coreMessage, message)
    }
}

/// Counters fed by the core's own log lines, so the two lines that matter to
/// input latency become numbers a session can record instead of text someone
/// has to watch for. The sink is the one place every core line already passes
/// through, the lines are low-volume by the sink's own contract, and counting
/// them here needs no edit to the vendored tree that emits them.
public enum CoreLogDiagnostics {
    /// `ControlStream.c`: "Control message took over 10 ms to send". The
    /// positive signal that the reliable control/input path stalled on the
    /// wire. Cumulative per connection; reset when the sink is installed.
    private static let controlSendStalls = Atomic<Int>(0)
    /// `InputStream.c`: "Input queue reached maximum size limit". The input
    /// packet queue backed up far enough to shed, which no client-side stat
    /// stamps.
    private static let inputQueueWarnings = Atomic<Int>(0)

    public static var counters: (controlSendStalls: Int, inputQueueWarnings: Int) {
        (controlSendStalls.load(ordering: .relaxed),
         inputQueueWarnings.load(ordering: .relaxed))
    }

    static func reset() {
        controlSendStalls.store(0, ordering: .relaxed)
        inputQueueWarnings.store(0, ordering: .relaxed)
    }

    /// Prefixes, not `contains`. Both lines start at the beginning of the
    /// message the core hands the sink (`ServalLogMessage` adds no prefix of
    /// its own), so a prefix test stops at the first character that differs
    /// instead of scanning every core line twice on a connection thread.
    static func count(_ message: String) {
        if message.hasPrefix("Control message took over 10 ms to send") {
            controlSendStalls.wrappingAdd(1, ordering: .relaxed)
        } else if message.hasPrefix("Input queue reached maximum size limit") {
            inputQueueWarnings.wrappingAdd(1, ordering: .relaxed)
        }
    }
}

/// Captures nothing, so it can become a C function pointer.
private let coreLogSink: @convention(c) (UnsafePointer<CChar>?) -> Void = { message in
    guard let message else { return }
    // The core's lines carry their own trailing newline.
    ServalCoreLog.write(String(cString: message).trimmingCharacters(in: .whitespacesAndNewlines))
}

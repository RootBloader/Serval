import CMoonlight
import Foundation

/// One streaming connection to one host.
///
/// This is the control plane and nothing else. Starting, stopping, and the
/// event stream live here; frames and audio samples never do. They go straight
/// from the C core's threads to the renderers this session was built with,
/// synchronously, with no actor in between. If a future change makes a frame
/// pass through this class, that change is wrong: see ``VideoRenderer`` for
/// what it would cost.
///
/// ### Lifetime
///
/// The C core holds one connection per process in file-scope state, so one
/// session can run at a time. A second ``start(target:settings:remoteInputKey:)``
/// while one is live throws ``SessionError/alreadyRunning``, whether it comes
/// from this object or another one.
///
/// A session is reusable: after ``stop()`` (or a `.terminated` event) it
/// returns to idle and can start again. ``events`` is a single stream for the
/// life of the object, so a consumer that keeps iterating across a restart
/// keeps working. Dropping the last reference to the session tears the
/// connection down and finishes the stream.
///
/// ### Order of operations
///
/// The host has to be told about this connection before the connection is
/// made. Both the AES key in ``RemoteInputKey/launchQueryItems`` and
/// ``AudioConfiguration/surroundAudioInfo`` go in the `/launch` request, and
/// the values passed here have to be the same ones. The reply's `sessionUrl0`
/// becomes ``StreamTarget/rtspSessionUrl``.
public final class StreamSession: Sendable {
    private let bridge: SessionBridge

    public init(video: any VideoRenderer, audio: any AudioRenderer) {
        bridge = SessionBridge(video: video, audio: audio)
    }

    deinit {
        // The bridge outlives this object if the core still has threads in it;
        // it finishes the event stream once they are down.
        bridge.shutdown()
    }

    /// Connects, and returns once the stream is running.
    ///
    /// `LiStartConnection` blocks for as long as the handshake takes and is
    /// documented as not thread-safe, so it runs on a private serial queue
    /// rather than on the caller's actor or the main thread. Progress arrives
    /// on ``events`` while this is in flight.
    ///
    /// Throws ``SessionError/invalidSettings(_:)`` for a value the core would
    /// reject, ``SessionError/alreadyRunning`` when a connection is already
    /// up, and ``SessionError/startFailed(stage:code:)`` when a stage fails.
    /// A ``stop()`` during a connect also surfaces as `startFailed`, because
    /// the core reports an interrupted connect the same way it reports a
    /// broken one.
    public func start(target: StreamTarget,
                      settings: StreamSettings,
                      remoteInputKey: RemoteInputKey) async throws {
        try await bridge.start(target: target, settings: settings, remoteInputKey: remoteInputKey)
    }

    /// Plays a saved clip on a loop in place of a connection, until ``stop()``.
    public func replay(_ clip: StreamClip) async throws {
        try await bridge.replay(clip)
    }

    /// Saves the next `seconds` of this stream's encoded video. Asks the host
    /// for a keyframe, which is where a clip has to start.
    public func recordClip(seconds: Int, bitrateKbps: Int) async throws -> StreamClip {
        try await bridge.recordClip(seconds: seconds, bitrateKbps: bitrateKbps)
    }

    /// Tears the connection down and returns once the core's threads are
    /// joined. Safe to call at any point, including during a connect, and safe
    /// to call twice.
    public func stop() async {
        await bridge.stop()
    }

    /// Sends one Cursor Sync ownership packet on the existing encrypted
    /// control stream. Position telemetry is host-originated; the client only
    /// sends acquire/release ownership changes here.
    @discardableResult
    public func sendCursorSync(_ packet: CursorSyncPacket) -> Int32 {
        bridge.sendCursorSync(packet)
    }

    /// Sends one Opus packet of microphone audio on the audio socket, the
    /// opposite direction to the game audio arriving on it.
    @discardableResult
    public func sendMicrophone(_ packet: UnsafeRawBufferPointer) -> Int32 {
        bridge.sendMicrophonePacket(packet)
    }

    /// Progress, status changes, and the final termination.
    ///
    /// One stream per session, buffered, so events emitted before anyone
    /// iterates are not lost. It carries no video or audio data and never will.
    ///
    /// One stream per connection attempt. `AsyncStream` is single-consumer and
    /// is finished for good once its iteration is cancelled, so a session that
    /// handed out one stream for its whole life would connect on the second
    /// attempt and have no way to say so.
    /// A fresh stream for the attempt about to start. Call it immediately
    /// before ``start(target:settings:remoteInputKey:)`` and iterate it while
    /// that call runs, so the stage events and `connected` are seen.
    ///
    /// One stream per attempt, not per session: an `AsyncStream` is
    /// single-consumer and is over once its iteration is cancelled, so a
    /// session that handed out the same stream twice would connect on the
    /// second attempt and have no way to report it.
    public func makeEvents() -> AsyncStream<SessionEvent> {
        bridge.makeEvents()
    }
}

/// The session is where microphone packets go, because it is the thing that
/// owns the connection they travel on.
///
/// Conformance lives in an extension rather than on the declaration so the
/// audio module's protocol does not become part of what a session fundamentally
/// is: a session that nobody points a microphone at behaves exactly as before.
extension StreamSession: MicrophonePacketSink {
    public func sendMicrophonePacket(_ packet: UnsafeRawBufferPointer) {
        sendMicrophone(packet)
    }

    /// Round-trip time to the host from the control stream's ENet statistics,
    /// in milliseconds, or nil when there is no connection or the host is too
    /// old to use ENet for control.
    ///
    /// For a stats overlay. Cheap enough to call per frame, but it is a
    /// snapshot of a value the core updates on its own schedule, so polling it
    /// faster than the display updates buys nothing.
    public static func estimatedRTT() -> (milliseconds: UInt32, variance: UInt32)? {
        guard ActiveSession.isPublished else { return nil }
        var milliseconds: UInt32 = 0
        var variance: UInt32 = 0
        guard LiGetEstimatedRttInfo(&milliseconds, &variance) else { return nil }
        return (milliseconds, variance)
    }

    /// Frames the core has decoded off the wire and not yet handed to the
    /// renderer. A number that stays above zero means the renderer is not
    /// keeping up with the host.
    public static func pendingVideoFrames() -> Int {
        guard ActiveSession.isPublished else { return 0 }
        return Int(LiGetPendingVideoFrames())
    }

    /// Query parameters the C core wants appended to `/launch` and `/resume`,
    /// from `LiGetLaunchUrlQueryParameters()`. They advertise which protocol
    /// extensions this core build supports; a Sunshine host reads them and
    /// enables the matching behaviour, and omitting them silently gives up
    /// features the core is expecting to have.
    ///
    /// The core returns them as a raw query fragment (`&corever=1`), which is
    /// split here so callers can keep composing `[URLQueryItem]`.
    public static var coreLaunchQueryItems: [URLQueryItem] {
        String(cString: LiGetLaunchUrlQueryParameters())
            .split(separator: "&", omittingEmptySubsequences: true)
            .compactMap { pair in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let name = parts.first, !name.isEmpty else { return nil }
                return URLQueryItem(name: String(name),
                                    value: parts.count > 1 ? String(parts[1]) : nil)
            }
    }
}

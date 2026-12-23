import CMoonlight
import Foundation

/// Everything a running session reports, in the order the C core reports it.
///
/// A connection attempt produces a `stageStarting`/`stageComplete` pair per
/// stage (there are eleven), then `connected`. A failure produces
/// `stageFailed` instead of the matching `stageComplete`, and no `connected`.
/// Either way the last event of a session is `terminated`.
public enum SessionEvent: Sendable, Hashable {
    /// A connection stage is about to run. The string is `LiGetStageName`'s,
    /// which is stable across core versions and safe to show a user.
    case stageStarting(String)
    case stageComplete(String)
    /// A stage failed. The connection attempt is over; `terminated` follows.
    case stageFailed(String, errorCode: Int32)
    /// Every stage finished. Video and audio are flowing.
    case connected
    /// The core's own read of how the connection is holding up.
    case statusUpdate(SessionStatus)
    /// The host stopped acknowledging the control stream. Not an end: the core
    /// is still retransmitting, and it has seconds to go before the peer
    /// timeout gives up. Video and audio have already stopped by the time this
    /// arrives, so the picture on screen is frozen.
    case interrupted
    /// The host started answering again after ``interrupted``. The same
    /// session, still running; nothing was restarted.
    case resumed
    /// The session is over, whether the user stopped it or it broke.
    case terminated(SessionTermination)
    /// Diagnostics from the session bridge. Not the C core's log stream: that
    /// callback is C-variadic and cannot be implemented in Swift, so it is
    /// left unset and the core's own logging goes to stdout as usual.
    case log(String)
    /// A Caracal Cursor Sync packet received on the encrypted control stream.
    case cursorSync(CursorSyncPacket)
}

/// The core's connection quality signal, from `CONN_STATUS_*`.
public enum SessionStatus: Sendable, Hashable {
    case okay
    /// The core is losing enough packets that the user is about to notice.
    /// Worth an overlay; not worth tearing the stream down.
    case poorConnection

    init(rawValue: Int32) {
        self = rawValue == CONN_STATUS_POOR ? .poorConnection : .okay
    }
}

/// Why a session ended.
public enum SessionTermination: Sendable, Hashable {
    /// The user stopped it, or the host closed the app it was streaming.
    case graceful
    /// It broke. `message` says what happened and what to check.
    case error(code: Int32, message: String)

    /// Builds the termination the core's `connectionTerminated` error code
    /// means. Code 0 is `ML_ERROR_GRACEFUL_TERMINATION`: the host closed the
    /// game on purpose, which is a normal end to a session and not a failure.
    init(errorCode: Int32) {
        if errorCode == ML_ERROR_GRACEFUL_TERMINATION {
            self = .graceful
        } else {
            self = .error(code: errorCode, message: SessionTermination.message(for: errorCode))
        }
    }

    /// Plain-language cause plus, where the core can name them, the ports to
    /// check. The core knows which ports a given failure implicates; repeating
    /// that mapping in Swift would only let the two drift apart.
    static func message(for errorCode: Int32) -> String {
        let cause: String
        switch errorCode {
        case ML_ERROR_NO_VIDEO_TRAFFIC:
            cause = "No video data arrived from the host."
        case ML_ERROR_NO_VIDEO_FRAME:
            cause = """
                Video data arrived but no complete frame did. \
                The connection is unstable or the bitrate is too high for it.
                """
        case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
            // The host closed the session before the first frame. Protected
            // content has its own code, ML_ERROR_PROTECTED_CONTENT, so this is
            // not it. The measured case was a resume whose app had been stopped
            // on the host while the resume was being set up.
            cause = """
                The host closed the stream before sending a picture, which \
                usually means what it was streaming had stopped on the host. \
                Reconnecting starts it again.
                """
        case ML_ERROR_PROTECTED_CONTENT:
            cause = "The host stopped the stream because protected content was on screen."
        case ML_ERROR_FRAME_CONVERSION:
            cause = """
                The host could not convert its frames for streaming. \
                With HDR on, this usually means the host's desktop resolution \
                does not match the stream resolution.
                """
        default:
            cause = "The stream ended unexpectedly (error \(errorCode))."
        }

        let ports = portList(LiGetPortFlagsFromTerminationErrorCode(errorCode))
        return ports.isEmpty ? cause : "\(cause) Check that these ports are open on the host: \(ports)."
    }

    /// The message for a connection that never established, where the useful
    /// fact is which stage broke rather than an `ML_ERROR_*` code.
    static func message(stage: Int32, code: Int32) -> String {
        let cause = "The connection failed during \(ConnectionStage.name(stage)) (error \(code))."
        let ports = portList(LiGetPortFlagsFromStage(stage))
        return ports.isEmpty ? cause : "\(cause) Check that these ports are open on the host: \(ports)."
    }

    /// Renders a `ML_PORT_FLAG_*` set through the core's own stringifier.
    static func portList(_ flags: UInt32) -> String {
        guard flags != 0 else { return "" }
        // Sized for the full flag set; the core truncates rather than
        // overruns if it ever grows past this.
        var buffer = [CChar](repeating: 0, count: 256)
        LiStringifyPortFlags(flags, ", ", &buffer, Int32(buffer.count))
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                      as: UTF8.self)
    }
}

/// What can go wrong on the way into a stream.
public enum SessionError: Error, Sendable {
    /// This session is already starting, running, or stopping. The C core
    /// supports one connection at a time, process-wide, so a second session
    /// object cannot start one either while the first holds it.
    case alreadyRunning
    /// A connection stage failed. `stage` is `LiGetStageName`'s name for it
    /// and `code` is the core's error, which is usually a negative errno or a
    /// platform socket error.
    case startFailed(stage: String, code: Int32)
    /// A value would have been rejected or silently reinterpreted by the core.
    /// The string names the field and the value.
    case invalidSettings(String)
}

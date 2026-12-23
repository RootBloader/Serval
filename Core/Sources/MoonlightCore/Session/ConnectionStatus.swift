import Foundation

/// The one vocabulary for connection and session state, shared by the host
/// browser and the stream window.
///
/// The app keeps two internal state machines: ``HostStatus`` for a host the
/// browser is looking at, and ``StreamPhase`` for a session on screen. Both map
/// into this type, so the words and the actions a user sees come from one place
/// no matter which surface is showing them. The browser renders it inline in a
/// sidebar row and the detail pane; the stream renders it as a card before the
/// first frame and a floating toast after.
///
/// The type carries no UI: no colors, no fonts, no SwiftUI. It answers what the
/// state is, what to call it, whether it is still working, and which actions it
/// offers. Each surface decides how to draw that.
public enum ConnectionStatus: Sendable, Equatable {
    /// A host that has not been checked since the window opened.
    case unknown
    /// A check is in flight.
    case checking
    /// Paired, answering, and idle. Ready to stream.
    case ready
    /// Paired and answering, with a session already running on the host.
    case busy
    /// Answering, but this client is not paired with it.
    case unpaired
    /// Did not answer. `reason` says what to check.
    case offline(reason: String)
    /// A stream is coming up for the first time. `stage` is the step in progress.
    case connecting(stage: String)
    /// A stream that dropped is coming back. `stage` is the step in progress.
    case reconnecting(stage: String)
    /// Video and audio are flowing.
    case streaming
    /// A live stream that stopped arriving. The host has gone quiet and the
    /// picture on screen is frozen, but nothing has ended: the core is still
    /// retransmitting, and the session picks up where it left off if the host
    /// answers before the peer timeout expires. Only a stream reaches this;
    /// a host being browsed has ``offline`` for not answering.
    case interrupted
    /// The session ended on purpose: the host closed it, the user left, or the
    /// Mac slept. `canReconnect` is whether the app is still on the host.
    case ended(title: String, detail: String, canReconnect: Bool)
    /// The session broke, or never started. `canReconnect` is whether trying
    /// again could pick the app up where it was.
    case failed(title: String, detail: String, canReconnect: Bool)

    /// An action a surface can offer for the current state.
    public enum Action: Sendable, Equatable, Hashable {
        /// Start the session again. Resumes the app when it is still running.
        case reconnect
        /// Leave and go back to the host browser.
        case done
        /// Abandon a connection attempt in progress.
        case cancel
    }

    /// A coarse health signal for a status dot, kept UI-framework-free so the
    /// app owns the actual color.
    public enum Indicator: Sendable, Equatable {
        /// Ready to stream.
        case ready
        /// A session is running.
        case busy
        /// Answering, but something needs the user (not paired).
        case warning
        /// Not answering.
        case offline
        /// Nothing known yet, or a check is running.
        case idle
        /// A connection is being brought up.
        case connecting
        /// A stream is live.
        case live
        /// A stream broke.
        case error
    }
}

public extension ConnectionStatus {
    /// A compact label for a dense row, the host sidebar's.
    var shortLabel: String {
        switch self {
        case .unknown: "Not checked yet"
        case .checking: "Checking"
        case .ready: "Ready"
        case .busy: "In a session"
        case .unpaired: "Not paired"
        case .offline: "Offline"
        case .connecting: "Connecting"
        case .reconnecting: "Reconnecting"
        case .streaming: "Streaming"
        case .interrupted: "Interrupted"
        case .ended(let title, _, _): title
        case .failed(let title, _, _): title
        }
    }

    /// The headline for a roomier surface: the detail pane, or the stream card
    /// and toast.
    var title: String {
        switch self {
        case .unknown: "Not checked yet"
        case .checking: "Checking"
        case .ready: "Ready"
        case .busy: "In a session"
        case .unpaired: "Not paired"
        case .offline: "Offline"
        case .connecting(let stage), .reconnecting(let stage): stage
        case .streaming: "Streaming"
        case .interrupted: "Connection interrupted"
        case .ended(let title, _, _), .failed(let title, _, _): title
        }
    }

    /// The second line, where a state has one.
    var detail: String? {
        switch self {
        case .offline(let reason):
            reason.isEmpty ? nil : reason
        case .ended(_, let detail, _), .failed(_, let detail, _):
            detail.isEmpty ? nil : detail
        default:
            nil
        }
    }

    /// Whether the state is still working, so a surface shows a spinner rather
    /// than a glyph.
    var isInProgress: Bool {
        switch self {
        case .checking, .connecting, .reconnecting, .interrupted: true
        default: false
        }
    }

    /// The SF Symbol for the states that show a glyph. Nil for the in-progress
    /// states, which show a spinner instead.
    var symbolName: String? {
        switch self {
        case .checking, .connecting, .reconnecting, .interrupted: nil
        case .ready, .streaming: "checkmark.circle"
        case .busy: "play.circle"
        case .unpaired: "lock.open"
        case .offline: "wifi.exclamationmark"
        case .unknown: "circle.dotted"
        case .ended: "bolt.horizontal.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    /// The health signal for a status dot.
    var indicator: Indicator {
        switch self {
        case .ready: .ready
        case .busy: .busy
        case .streaming: .live
        case .unpaired: .warning
        case .offline: .offline
        case .unknown, .checking: .idle
        case .connecting, .reconnecting, .interrupted: .connecting
        case .ended: .idle
        case .failed: .error
        }
    }

    /// The actions this state offers, in the order a surface should lay them
    /// out: the primary action last, so it sits on the trailing edge.
    var actions: [Action] {
        switch self {
        case .connecting, .reconnecting:
            [.cancel]
        case .ended(_, _, let canReconnect), .failed(_, _, let canReconnect):
            canReconnect ? [.done, .reconnect] : [.done]
        default:
            []
        }
    }

    /// Whether the state waits on the user rather than on the network.
    var isActionable: Bool {
        switch self {
        case .ended, .failed: true
        default: false
        }
    }
}

// MARK: - Derivations

public extension ConnectionStatus {
    /// The unified status for a host the browser is looking at.
    ///
    /// `isPaired` is the record's pair state, which ``HostStatus`` does not
    /// carry: a host answers the same whether or not this client paired with
    /// it, and the difference is what separates "ready" from "not paired".
    static func host(_ status: HostStatus, isPaired: Bool) -> ConnectionStatus {
        switch status {
        case .unknown:
            .unknown
        case .checking:
            .checking
        case .unreachable(let reason):
            .offline(reason: reason)
        case .networkBlocked:
            // Offline for display purposes: the sidebar dot should read the
            // same as any host that is not answering. The detail pane is
            // where the real explanation and the Settings button live.
            .offline(reason: "macOS is blocking Serval's local network access.")
        case .online(let info):
            if !isPaired {
                .unpaired
            } else if info.sessionActive {
                .busy
            } else {
                .ready
            }
        }
    }

    /// The unified status for a session on screen.
    ///
    /// After the first displayed frame, a reconnect shows a toast over the
    /// last frame. Before that, the status fills the stream surface.
    ///
    /// `userRequestedEnd` is whether the user asked for the end this session
    /// reached. An end that was asked for never derives a
    /// reconnectable status, whatever the app on the host is doing: the
    /// reconnect offer belongs to streams that died unrequested, connection
    /// lost or host-terminated, and to nothing else.
    ///
    /// `isInterrupted` is whether the core's silence watchdog is currently
    /// reporting the host as unanswering. It only changes a running stream,
    /// which is the one phase where the window otherwise says nothing and a
    /// frozen picture has to speak for itself. A connect that stalls already
    /// has its stage on screen, and an ended session has its own words.
    static func stream(_ phase: StreamPhase, hasStreamed: Bool,
                       userRequestedEnd: Bool = false,
                       isInterrupted: Bool = false) -> ConnectionStatus {
        switch phase {
        case .connecting(let stage):
            hasStreamed ? .reconnecting(stage: stage) : .connecting(stage: stage)
        case .streaming:
            isInterrupted ? .interrupted : .streaming
        case .ended(let ending):
            ending.isFailure
                ? .failed(title: ending.title, detail: ending.message,
                          canReconnect: ending.canReconnect && !userRequestedEnd)
                : .ended(title: ending.title, detail: ending.message,
                         canReconnect: ending.canReconnect && !userRequestedEnd)
        }
    }
}

// MARK: - Host state

/// What the app knows about a host right now, on top of what the store
/// remembers. A record says whether we paired with a machine; this says whether
/// it answered a moment ago. Maps into ``ConnectionStatus`` for display.
public enum HostStatus: Equatable, Sendable, Hashable {
    case unknown
    case checking
    case online(ServerInfo)
    case unreachable(String)
    /// macOS refused this app the local network (`LocalNetworkAccess`
    /// verified the denial), so every host reads offline while the PCs are
    /// fine. Its own case because the fix is a Settings switch on this Mac,
    /// not anything on a host, and the UI should say so instead of the
    /// generic not-answering advice.
    case networkBlocked

    public var serverInfo: ServerInfo? {
        if case .online(let info) = self { return info }
        return nil
    }
}

// MARK: - Stream state

/// What the stream window is showing right now. Maps into ``ConnectionStatus``
/// for display; the controller keeps this as its own working state because the
/// connect, capture, and teardown paths key off it directly.
public enum StreamPhase: Equatable, Sendable, Hashable {
    case connecting(String)
    case streaming
    case ended(StreamEnding)

    public var isStreaming: Bool { self == .streaming }

    /// Whether the session is over, whatever ended it.
    ///
    /// The stream view is still on screen in this phase, showing the ended
    /// card over the last frame, so "the view exists" is not the same as "a
    /// session exists". Anything that only belongs to a live session asks
    /// this rather than assuming the window means one.
    public var isEnded: Bool {
        if case .ended = self { return true }
        return false
    }
}

/// Why a stream stopped, in terms the window can put on screen.
public struct StreamEnding: Equatable, Sendable, Hashable {
    public var title: String
    public var message: String
    /// Whether the app is still running on the host, which decides if
    /// reconnecting would resume it.
    public var canReconnect: Bool
    /// Whether the stream broke rather than ended cleanly. A clean end is the
    /// host closing the session, the user leaving, or the Mac sleeping; a
    /// failure is a dropped connection, a stage that failed, or a launch that
    /// never started. The two read differently: a failure gets the warning
    /// glyph, a clean end the plain one.
    public var isFailure: Bool
    /// The diagnostic code this ending was logged under, like "SES-040". The
    /// window prints it small on the ended card so a screenshot or a verbal
    /// report can be matched to its line in serval.log.
    public var code: String?

    public init(title: String, message: String, canReconnect: Bool, isFailure: Bool = false,
                code: String? = nil) {
        self.title = title
        self.message = message
        self.canReconnect = canReconnect
        self.isFailure = isFailure
        self.code = code
    }
}

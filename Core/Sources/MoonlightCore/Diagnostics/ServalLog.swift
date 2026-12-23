import Foundation
import os

/// Which of the two files an event belongs in.
///
/// This is the whole routing rule. A call site names a ``DiagnosticCode`` and
/// never picks a destination, so an event cannot end up in the wrong file by
/// being logged from the wrong place.
public enum LogScope {
    /// `serval.log`: everything that outlives a stream. Also mirrored to the
    /// unified log, unless the code opts out.
    case app
    /// `session-<epoch>.log`: everything belonging to one stream attempt.
    /// Never mirrored to the unified log, because this is the high-volume half
    /// and the unified log is a shared resource.
    ///
    /// A session-scope event logged with no session open falls back to the app
    /// log rather than being dropped. That is deliberate: the events worth
    /// having on a failed start are exactly the ones that fire before a session
    /// log could exist.
    case session
}

/// A stable code for a diagnostic condition. Every line in either log carries
/// one, so any line traces back to exactly one symbol.
///
/// `DEBUGGING.md` at the repository root is the chart: it maps each code to the
/// file and symbol that emits it. Raw values are stable once shipped, and a
/// retired code is never reused for a different condition, because that would
/// make an old log read as something it is not.
public enum DiagnosticCode: String, Sendable {

    // MARK: - APP, lifecycle

    /// The app finished launching, with its version and build.
    case launched = "APP-001"

    // MARK: - SES, one stream attempt

    /// A Desktop start was requested, naming the host and whether it resumes.
    case sessionStarting = "SES-004"
    /// The core reported the session connected.
    case sessionStart = "SES-001"
    /// The session ended, with the reason.
    case sessionEnd = "SES-002"
    /// The one-line measurement summary. App scope on purpose: it is the line
    /// worth keeping past the stream that produced it. The readouts
    /// (`serval://diagnostics?kind=summary` and the diagnostics intent) answer
    /// from the durable `session-summary.json` record rather than this line;
    /// the line stays for anyone reading the log itself. `StreamController`
    /// writes a second copy into the session log so a session file is still
    /// self-contained.
    case sessionSummary = "SES-003"
    /// A stage of the connect sequence reported progress or a message.
    case sessionStage = "SES-005"
    /// The stream window attached. Advanced Profiling only.
    case sessionState = "SES-006"
    /// How long the host took to answer a launch, resume or cancel, which of
    /// them was chosen and why, and whether a cancel arrived.
    case hostRequest = "SES-007"
    /// The host closed the session.
    case terminated = "SES-020"
    /// The host says a Desktop session is already active.
    case hostBusy = "SES-030"
    /// The start attempt failed.
    case startFailed = "SES-040"
    /// The on-disk session-key archive could not be read or written.
    ///
    /// `SessionKeyStore` is what lets a relaunched Serval rejoin the session a
    /// crash left running on the host, so a failing archive does not break any
    /// stream, it only makes the next unexpected exit unresumable. App scope:
    /// the archive is durable state, and its erase runs after the session log
    /// has closed.
    case sessionKeyStoreFailed = "SES-050"
    /// A second start arrived while one was still in flight and was refused.
    /// Its own code because a duplicate start is otherwise invisible:
    /// ``sessionStart`` is emitted on every connect, reconnects included, so
    /// two of those lines cannot tell two sessions from one that reconnected.
    ///
    /// App scope by construction: it can only fire while a first start is still
    /// connecting, so no session log can exist yet.
    case duplicateStartRefused = "SES-060"
    /// The latest-attempt summary record could not be read or written.
    ///
    /// `SessionSummaryStore` is what lets the diagnostics readouts answer for
    /// a failed connect and for the launch before this one, so a failing store
    /// breaks no stream; it only leaves "what happened last time" unanswered.
    /// App scope for the same reason SES-050 is: durable state, written after
    /// the session log has closed.
    case sessionSummaryStoreFailed = "SES-070"

    // MARK: - NET, network conditions

    /// The core reports packet loss, moonlight-qt's `CONN_STATUS_POOR`.
    case poorConnection = "NET-010"
    /// One line per episode of video loss: frames lost, reference-frame
    /// invalidations and keyframe requests, and how long it lasted. Stands in
    /// for the core's per-frame lines, which only Advanced Profiling keeps.
    case videoLossRecovered = "NET-011"
    /// The host stopped acknowledging the control stream, or started again.
    /// One code for both edges: a line with no recovery after it is a drop that
    /// went on to end the session, and the gap between the two is how long the
    /// picture was frozen.
    case connectionInterrupted = "NET-020"
    /// Streaming over Wi-Fi with Ethernet connected and unused.
    case wifiBesideEthernet = "NET-040"

    // MARK: - PERF, the performance watchdog

    /// The 1 Hz sampler judged the stream degraded at the far end: the host's
    /// encoder or the link between the two machines.
    case performanceWarning = "PERF-001"
    /// This Mac could not keep up with frames the host and the link delivered
    /// on time. Split out of ``performanceWarning`` because the three remedies
    /// have nothing in common: a slow host wants encoder settings, a lossy link
    /// wants a lower bitrate, and this wants something else on this Mac to stop.
    case macSaturated = "PERF-002"
    /// Mouse motion arrived in batches while the rest of the stream kept up,
    /// which is the one case where the mouse's own polling rate is the cause.
    /// Gated on this Mac being otherwise healthy: the same batching is what a
    /// saturated `WindowServer` produces at any polling rate.
    case mousePollingRate = "PERF-003"

    // MARK: - HDR, colour

    /// The HDR-auto decision, with everything it saw at the moment it decided.
    case hdrNegotiation = "HDR-R01"
    /// A screen-parameter change, with the display's EDR reading. Coalesced:
    /// macOS posts the notification at display refresh rate while headroom
    /// ramps, so the line carries the settled reading and how many
    /// notifications collapsed into it.
    ///
    /// `HDR-R02` is retired: it belonged to an EDR re-assert loop that was
    /// removed, and reusing a shipped code would make two unrelated
    /// conditions read alike in old logs.
    case screenParametersChanged = "HDR-R03"
    /// A colour-path state change inside a stream, stamped with milliseconds
    /// since setup. Advanced Profiling only.
    case colorTransition = "HDR-T01"
    /// A decoded-luma reading. Advanced Profiling only.
    case colorLuma = "HDR-L01"
    /// The host pushed an HDR-mode change through `setHdrMode`.
    case hdrHostPush = "HDR-P01"
    /// HDR mastering metadata was read and accepted.
    case hdrMetadataAccepted = "HDR-M01"
    /// HDR metadata was rejected for zero mastering luminance.
    case hdrMetadataRejected = "HDR-M02"
    /// Caracal Color sent the display profile to the host, with the profile
    /// name, the branch it qualified for, and the negotiated mode.
    case colorMirrorSent = "HDR-C01"
    /// The host applied the profile: mechanism, slot, source branch, and the
    /// host display's own mode as it reported them.
    case colorMirrorApplied = "HDR-C02"
    /// The host refused or failed the apply, or the transport gave no
    /// answer, or the negotiated mode and the host display's mode disagree.
    /// The message says which.
    case colorMirrorRefused = "HDR-C03"
    /// The session ended and the SDR tagging switch went back to the
    /// pre-feature tags. Host-side slot restore is the host's own log's
    /// story; this line is the client's half of the revert.
    case colorMirrorReverted = "HDR-C04"

    // MARK: - HOST, records, discovery, reachability

    /// No address on record answered, or none was stored at all.
    case addressResolutionFailed = "HOST-010"
    /// One address did not answer over TLS.
    case addressNoTLSAnswer = "HOST-011"
    /// No address answered over TLS, listing what was tried.
    case addressNoneAnswered = "HOST-012"
    /// One address did not answer an unpinned TLS connection either.
    case addressNoUnpinnedAnswer = "HOST-013"
    /// The host answers TLS but its stored certificate no longer matches.
    case certificateMismatch = "HOST-014"
    /// Answers correctly, but speaks a different Caracal wire protocol.
    case hostProtocolMismatch = "HOST-015"
    /// This Mac's own network path changed: what it is now, and which
    /// failing hosts were reprobed outside their backoff because of it.
    case clientPathChanged = "HOST-016"
    /// A host that was failing, or not yet checked, answered: where and how
    /// fast. Also the address a launch probe settled on.
    case hostAnswered = "HOST-017"
    /// macOS denied local network access.
    case localNetworkDenied = "HOST-020"
    /// Pairing failed.
    case pairingFailed = "HOST-040"
    /// Pairing succeeded.
    case pairingSucceeded = "HOST-041"
    /// A host that was paired proved it no longer knows this client, so the
    /// record went back to unpaired. Reinstalling the host is the usual cause.
    case pairingRevoked = "HOST-050"
    /// Removing a host from Serval also took this Mac off the host's paired
    /// devices, or tried to and says why it could not.
    case hostUnpairedOnRemoval = "HOST-051"
    /// Stored hosts that discovery saved without a pairing were dropped.
    case hostStoreDroppedStale = "HOST-060"
    /// A discovered host was folded into an existing record at another address.
    case hostStoreFoldedAddress = "HOST-061"
    /// Two paired records describe the same machine; the older one was kept.
    case hostStoreMergedPaired = "HOST-062"
    /// The client identity is ready to present.
    case identityReady = "HOST-070"
    /// The client identity could not be loaded or created.
    case identityUnavailable = "HOST-071"
    /// Wake-on-LAN packets were sent.
    case wakeSent = "HOST-090"
    /// A wake-on-LAN packet could not be sent.
    case wakeFailed = "HOST-091"

    // MARK: - PAIR, the pairing transcript

    /// A pairing attempt began.
    case pairingStarted = "PAIR-001"
    /// One request or response of the raw pairing exchange, as JSON.
    ///
    /// Debug builds only, and the one code that never reaches the unified log:
    /// a transcript line holds the host and client certificates and the
    /// challenge material for that pairing, and multi-kilobyte hex in the
    /// system log is both a disclosure and the kind of volume this whole
    /// design exists to stop.
    case pairingTranscript = "PAIR-010"

    // MARK: - VID, the video renderer

    /// A paced display sample could not be created.
    case videoSampleFailed = "VID-001"
    /// The paced display renderer reported a failure and was flushed.
    case videoRendererFailed = "VID-002"
    /// No display link for a specific display; falling back to all displays.
    case videoDisplayLinkForDisplayFailed = "VID-010"
    /// No display link could be created at all.
    case videoDisplayLinkFailed = "VID-011"
    /// The display-link callback could not be set.
    case videoDisplayLinkCallbackFailed = "VID-012"
    /// The display link would not start.
    case videoDisplayLinkStartFailed = "VID-013"
    /// What the core settled on for video, which the request does not say: a
    /// format can be dropped for one this Mac cannot decode.
    case videoNegotiated = "VID-020"

    // MARK: - AUD, audio

    /// The host's Opus configuration is not playable as described.
    case audioConfigurationUnplayable = "AUD-001"
    /// Core Audio has no format for that channel count and rate.
    case audioLayoutRejected = "AUD-002"
    /// No Opus decoder could be created for this stream.
    case audioDecoderUnavailable = "AUD-003"
    /// The engine failed to start or restart.
    case audioEngineFailed = "AUD-004"
    /// The audio route or format settled, with what it settled on.
    case audioRouteSettled = "AUD-005"
    /// `AUD-009` is retired: it reported that echo cancellation could not be
    /// enabled, and there is no longer anything to report. Voice processing was
    /// removed from the capture path because a VoiceProcessingIO unit spans
    /// capture and playback and cannot have its two halves on different
    /// devices, which is incompatible with letting somebody choose an input
    /// device. Reusing a shipped code would make old logs read as something
    /// they are not.
    ///
    /// The microphone started, with the device and format it opened.
    case microphoneStarted = "AUD-006"
    /// The microphone stopped, with what it sent while it ran.
    case microphoneStopped = "AUD-007"
    /// The microphone could not start. The stream is unaffected: a mic that
    /// will not open is a mic that is off, never a reason to drop a stream.
    case microphoneUnavailable = "AUD-008"
    /// The requested microphone was not attached, so the system default was
    /// opened instead. One line per start, not per packet.
    case microphoneDeviceSubstituted = "AUD-010"
    /// The Xbox 360 voice effect was switched on or off mid-stream.
    case microphoneEffectToggled = "AUD-011"
    /// The microphone picked up sound above the noise floor, once per run. Its
    /// absence beside a healthy packet count is the signature of a device that
    /// opened and then delivered nothing but silence.
    case microphoneLevel = "AUD-012"
    /// The microphone start path reached a decision point: what macOS says the
    /// permission is, and every reason the start can be abandoned after the
    /// prompt. All of these were silent returns, which made a stream with no
    /// microphone indistinguishable from one that never asked for it.
    case microphoneAccess = "AUD-013"
    /// The input hardware changed under a running capture and capture was
    /// reopened against what it looks like now. One line per transition, with
    /// the device and format on each side of it.
    case microphoneReconfigured = "AUD-014"
    /// Capture could not be reopened after such a change, so the microphone is
    /// off for the rest of the stream. Distinct from ``microphoneUnavailable``,
    /// which means it never opened at all: this one means it worked and then
    /// the hardware went away. The stream is unaffected either way.
    case microphoneLost = "AUD-015"
    /// The output hardware changed under a running stream and playback was
    /// rebuilt against what it looks like now. One line per transition, with the
    /// device rate on each side of it. Its absence after an output device
    /// changed is the signature of the silence this code was added for.
    case audioOutputRebuilt = "AUD-016"

    // MARK: - INP, input

    /// One captured mouse-motion event took far longer than normal to reach the
    /// protocol core, split at AppKit's local-monitor boundary.
    case inputSpike = "INP-001"
    /// A translated editing chord arrived while a different one was still
    /// recorded as physically held, which means the earlier chord's key-up was
    /// never delivered. The stale record is dropped and the new chord runs.
    case editingChordStale = "INP-002"
    /// macOS global hotkeys could not be disabled for keyboard capture.
    case inputHotkeyDisableFailed = "INP-020"
    /// macOS global hotkeys could not be restored after keyboard capture.
    case inputHotkeyRestoreFailed = "INP-021"
    /// A GameController mouse started or stopped delivering raw deltas, with the
    /// device name and how many are delivering after the change. One code for
    /// both edges: the line says which way it went, and the count says what the
    /// state is, so a pair of lines with no count change is a device that came
    /// back rather than two separate mice.
    case mouseDevice = "INP-030"
    /// The stream is on a display that refreshes faster than the main one, so
    /// macOS is reporting mouse movement at the slower of the two.
    ///
    /// macOS aligns mouse event delivery to the **main** display's refresh, not
    /// to the display the window is on, and there is no API to opt out:
    /// `NSEvent.isMouseCoalescingEnabled = false` keeps every event but does
    /// not change when they are handed over. Measured, the worst gap between
    /// two motion events sat at 16.8 ms with a 60 Hz main display and 4.2 ms
    /// with a 240 Hz one, one frame of whichever display held the menu bar.
    /// Logged only when the two rates actually differ, because the same cap on
    /// a single-rate setup costs nothing and is not worth a line.
    case inputRateGatedByMainDisplay = "INP-031"
    /// GameController stopped delivering mouse movement while macOS kept
    /// reporting it, so game input moved to macOS's mouse events; or it
    /// started delivering again and game input moved back. See
    /// `GameControllerSilence`.
    case gameControllerMouseSilent = "INP-032"
    /// One of a controller's haptic motors could not be prepared when it
    /// connected, with the locality, the step that failed, and the error. That
    /// motor stays silent, and a pad with no working motor is reported to the
    /// host without rumble.
    case controllerHapticsUnavailable = "INP-040"

    // MARK: - CUR, cursor sync

    /// A cursor-sync acquire went unacknowledged; capture proceeded without
    /// host placement.
    case cursorAcquireUnacknowledged = "CUR-001"
    /// One detailed cursor-sync trace line. Advanced Profiling only.
    case cursorTrace = "CUR-010"

    // MARK: - CLIP, Universal Clipboard

    // None of these carries clipboard contents. Direction, payload kind, byte
    // count, sequence, outcome, and duration are the whole vocabulary: a log
    // that quoted what somebody copied would be a disclosure, and the byte
    // count answers every question the text would.

    /// Sharing opened for this stream, with both baselines taken.
    case clipboardSessionStart = "CLIP-001"
    /// Sharing closed: waiters cancelled, observation stopped, state discarded.
    case clipboardSessionEnd = "CLIP-002"
    /// A client item reached Windows.
    case clipboardSent = "CLIP-010"
    /// A client item did not reach Windows, with why.
    case clipboardSendFailed = "CLIP-011"
    /// A pasteboard change was another device's Universal Clipboard promise,
    /// noted and left unread until a paste chord asks for it.
    case clipboardRemotePromiseHeld = "CLIP-012"
    /// A host item was applied to this Mac's pasteboard.
    case clipboardReceived = "CLIP-020"
    /// The host-to-client poll stopped, with why.
    case clipboardReceiveFailed = "CLIP-021"
    /// A paste chord was swallowed to wait for its item.
    case clipboardPasteWaited = "CLIP-030"

    // MARK: - CRT, Caracal Crate

    /// Crate: the drive's launch, enable, mount, arm, offers and pastes, and
    /// every failed request with its reason.
    ///
    /// The overlay says one thing for every file failure, deliberately. The
    /// log must not, and `CLIP-011`/`CLIP-021` only name the bucket the error
    /// fell into ("transport failed" covers a refused connection, a timeout,
    /// a cancelled range and an unexpected status alike, which is no use when
    /// a transfer succeeds once and then fails twice). Failed requests carry
    /// the route, the range, and the operating system's own error.
    case crate = "CRT-001"

    // MARK: - CORE, the C core

    /// The core's log sink was attached to this session.
    case coreAttached = "CORE-001"
    /// One line the core emitted on its own threads.
    case coreMessage = "CORE-002"

    // MARK: - FAST, WiFi Fastlane

    /// `awdl0` was brought down for a Wi-Fi stream.
    case fastlaneAWDLDown = "FAST-001"
    /// The helper did not bring `awdl0` down; the radio stays shared.
    case fastlaneAWDLDownFailed = "FAST-002"
    /// `awdl0` was brought back up after the stream.
    case fastlaneAWDLRestored = "FAST-003"
    /// The helper did not confirm the `awdl0` restore. The daemon restores it
    /// on disconnect regardless.
    case fastlaneAWDLRestoreUnconfirmed = "FAST-004"
    /// The helper did not answer in time.
    case fastlaneHelperTimeout = "FAST-005"
    /// The XPC call to the helper failed.
    case fastlaneHelperXPCFailed = "FAST-006"
    /// A Wi-Fi stream started while WiFi FastLane was not enabled.
    case fastlaneDisabledOnWifi = "FAST-007"
    /// The daemon was registered.
    case fastlaneRegistered = "FAST-010"
    /// Register threw, but the service reads as installed; treated as
    /// registered.
    case fastlaneRegisterOvertaken = "FAST-011"
    /// Registering the daemon failed.
    case fastlaneRegisterFailed = "FAST-012"
    /// The daemon was unregistered.
    case fastlaneUnregistered = "FAST-013"
    /// Unregister threw, but the service is gone; treated as removed.
    case fastlaneUnregisterOvertaken = "FAST-014"
    /// Unregistering the daemon failed.
    case fastlaneUnregisterFailed = "FAST-015"
    /// The daemon reads as registered and approved, but the helper did not
    /// answer a probe, so the Extensions tab shows "Not responding" instead of
    /// "On". Logged on the transition, not on every probe.
    case fastlaneHelperUnreachable = "FAST-016"

    // MARK: - PREF, preferences

    /// Key bindings could not be saved.
    case bindingsSaveFailed = "PREF-001"

    // MARK: - WIN, window and fullscreen

    /// A fullscreen or window-state transition.
    case fullscreenState = "WIN-001"

    /// The one move that gives the stream window the stream's shape, with the
    /// frame it started from and the frame it was asked for. Anything that
    /// moves the window between those two is a defect, so both are recorded.
    case streamWindowGeometry = "WIN-002"

    // MARK: - CTL, control URLs

    /// A `serval://` command, or its tagged reply. `Scripts/serval-ctl.sh`
    /// reads its own reply back out of the app log by matching its tag.
    case control = "CTL-001"
    /// The session log could not be created, so the stream's lines go to the
    /// app log instead.
    case sessionLogFailed = "DIAG-011"

    /// Which file this code's events belong in.
    ///
    /// `DIAG-010` is retired rather than reassigned: it reported that the
    /// per-second detail file could not be created, and that file no longer
    /// exists, so the condition cannot occur.
    public var scope: LogScope {
        switch self {
        case .launched,
             .sessionSummary,
             .duplicateStartRefused,
             .sessionKeyStoreFailed,
             .sessionSummaryStoreFailed,
             .hdrNegotiation,
             .screenParametersChanged,
             .addressResolutionFailed,
             .addressNoTLSAnswer,
             .addressNoneAnswered,
             .addressNoUnpinnedAnswer,
             .certificateMismatch,
             .hostProtocolMismatch,
             .clientPathChanged,
             .hostAnswered,
             .localNetworkDenied,
             .pairingFailed,
             .pairingSucceeded,
             .pairingRevoked,
             .hostUnpairedOnRemoval,
             .hostStoreDroppedStale,
             .hostStoreFoldedAddress,
             .hostStoreMergedPaired,
             .identityReady,
             .identityUnavailable,
             .wakeSent,
             .wakeFailed,
             .pairingStarted,
             .pairingTranscript,
             .fastlaneRegistered,
             .fastlaneRegisterOvertaken,
             .fastlaneRegisterFailed,
             .fastlaneUnregistered,
             .fastlaneUnregisterOvertaken,
             .fastlaneUnregisterFailed,
             .fastlaneHelperUnreachable,
             .bindingsSaveFailed,
             .sessionLogFailed,
             .control:
            return .app
        default:
            return .session
        }
    }

    /// Whether an app-scope event also goes to the unified log. Session-scope
    /// events never do, so this is only consulted for `.app`.
    var mirrorsToUnifiedLog: Bool {
        self != .pairingTranscript
    }
}

/// The one way anything in Serval writes a log line.
///
/// Two files, and the ``DiagnosticCode`` decides which: `serval.log` for what
/// outlives a stream, `session-<epoch>.log` for one stream attempt. Both are
/// written by ``DiagnosticsLog``, off the thread that produced the line, so a
/// stream never waits on its own logging.
///
/// The unified log gets app-scope events only, from the single `Logger` below.
/// Session events are the high-volume half, and mirroring them measurably
/// shortens the Mac's system-wide log retention.
public enum ServalLog {
    /// Where both logs live. The app is sandboxed, so this resolves inside the
    /// container; the Stream tab's Diagnostics section has a button that opens
    /// it, which is the intended way in.
    public static let directory = URL.applicationSupportDirectory
        .appending(path: "Serval", directoryHint: .isDirectory)
        .appending(path: "Diagnostics", directoryHint: .isDirectory)

    /// The app-lifetime log, truncated on every launch.
    public static let appLogURL = directory.appending(path: "serval.log")

    private static let logger = Logger(subsystem: "com.rootbloader.serval", category: "app")

    /// Opens the app log fresh for this run. Call once, early.
    public static func startAppLog() {
        DiagnosticsLog.shared.start(at: appLogURL)
    }

    /// One informational event.
    public static func event(_ code: DiagnosticCode, _ message: String) {
        write(code, message, failed: false)
    }

    /// One failure. Same routing, marked in the file and logged at `.error`.
    public static func failure(_ code: DiagnosticCode, _ message: String) {
        write(code, message, failed: true)
    }

    private static func write(_ code: DiagnosticCode, _ message: String, failed: Bool) {
        let line = "[\(code.rawValue)] " + (failed ? "ERROR: " : "") + message
        switch code.scope {
        case .session:
            // Falls back to the app log when no session is open, which is what
            // gives a failed start a record at all.
            DiagnosticsLog.writeToActiveStream(line)
        case .app:
            DiagnosticsLog.shared.write(line)
            guard code.mirrorsToUnifiedLog else { return }
            if failed {
                logger.error("[\(code.rawValue, privacy: .public)] \(message, privacy: .public)")
            } else {
                logger.log(level: .default,
                           "[\(code.rawValue, privacy: .public)] \(message, privacy: .public)")
            }
        }
    }

}

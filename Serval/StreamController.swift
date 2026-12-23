import AppKit
import MoonlightCore
import Observation
import Synchronization

/// Lock-free generation counter shared between `@MainActor` and the serial
/// microphone lifecycle queue so a cancelled start skips touching Core Audio.
private nonisolated final class MicrophoneGeneration: Sendable {
    private let value = Atomic<Int>(0)

    func advance() -> Int {
        value.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
    }

    func matches(_ expected: Int) -> Bool {
        value.load(ordering: .acquiring) == expected
    }
}

/// The numbers the overlay shows.
struct StreamStatistics: Equatable {
    /// Decoded frames per second: what actually reached the display.
    var framesPerSecond = 0
    /// Frames per second the C core handed to the decoder, decodable or not.
    /// Higher than ``framesPerSecond`` means the decoder is falling behind
    /// the network, which one fps number cannot show.
    var receivedFramesPerSecond = 0
    /// Frames dropped in the last second. The pipeline sheds frames at the
    /// end of every backed-up episode, so anything above zero here is that
    /// episode happening now, where the cumulative session count buries it.
    var droppedFrames = 0
    /// Time inside `VTDecompressionSessionDecodeFrame` itself, which with
    /// asynchronous decompression is the handoff to VideoToolbox, not the
    /// decode. The overlay's "Handoff" tile shows this; the real decode
    /// surfaces in ``clientMilliseconds``. See `VideoStatistics.lastDecodeDuration`.
    var decodeMilliseconds = 0.0
    /// Depth of the renderer's busiest stage at the sampling instant. Recorded
    /// only: it is taped as `q` and reaches the session summary, and no warning
    /// or overlay tile reads it. Depth short of the in-flight ceiling is the
    /// asynchronous decoder pipelining normally, not latency anyone feels, so a
    /// reader who treats it as a fault signal will be wrong — see
    /// ``evaluatePerformanceWarning()``, which used to.
    var queueDepth = 0
    /// The deepest decode or presentation stage got in the last second.
    /// ``queueDepth`` is the depth at the sampling instant; a spike that rose
    /// and drained between two samples only shows here. Taped as `qW`, and
    /// likewise recorded only.
    var worstQueueDepth = 0
    var clientMilliseconds = 0.0
    var worstClientMilliseconds = 0.0
    /// Advanced Profiling only. Core Video's callback cadence and predicted
    /// target, plus how long paced frames waited and whether enqueue missed
    /// that target. Zero while profiling or V-Sync is off.
    var cvDisplayLinkCallbacks = 0
    var cvDisplayPeriodMilliseconds = 0.0
    var cvCallbackLeadMilliseconds = 0.0
    var cvPacedFrames = 0
    var cvPacerWaitMilliseconds = 0.0
    var cvWorstPacerWaitMilliseconds = 0.0
    var cvPresentationLateMilliseconds = 0.0
    var cvLateFrames = 0
    var hostMilliseconds = 0.0
    /// The host's worst single frame in the last second. An encoder hitch
    /// disappears into the average; it does not disappear into this.
    var worstHostMilliseconds = 0.0
    var networkMilliseconds = 0.0
    var audioFramesPlayed = 0
    var audioBufferMilliseconds = 0.0
    var roundTripMilliseconds: UInt32?
    var jitterMilliseconds: UInt32?
    var lostAudioPackets = 0
    /// Render pulls that starved because the ring ran dry, cumulative since the
    /// stream began. Climbs at startup, then should stay flat; a steady climb
    /// through a session is the clock-drift signature.6 looks for.
    var audioUnderruns = 0
    /// Decoded packets the ring was too full to hold, cumulative. The other end
    /// of the same drift axis: this climbs instead when the producer clock is
    /// the faster one.
    var audioOverruns = 0
    /// The shallowest and deepest the ring got at a render pull during the last
    /// second. ``audioBufferMilliseconds`` is one instant a second, so a ring
    /// that drained and refilled between two samples read as steady; these two
    /// are what make that visible.
    var audioBufferMinMilliseconds = 0.0
    var audioBufferMaxMilliseconds = 0.0
    /// Starvation episodes in the last second, not since the stream began. The
    /// cumulative counters above cannot say whether ten underruns were ten bad
    /// moments or one bad minute at startup.
    var audioStarvationsInWindow = 0
    var audioUnderrunsInWindow = 0
    /// Frames written and read in the last second. Their running totals are the
    /// clock-drift measurement; per second they say whether the stream is
    /// carrying audio at all.
    var audioFramesWrittenInWindow = 0
    var audioFramesPlayedInWindow = 0
    /// Frames given back this second to stop the buffer ratcheting deeper. It
    /// should move only while the depth is above its watermark and stop as soon
    /// as it is back in range. A value that never returns to zero means the
    /// correction has become a steady state and wants a resampler instead.
    var audioFramesTrimmedInWindow = 0
    /// The cushion playback is holding now. It grows a packet per starvation
    /// and decays back while the link behaves, so a value stuck at the ceiling
    /// is a link that never stops dropping rather than a tuning mistake.
    var audioBufferTargetMilliseconds = 0.0
    /// Which motion transports the router acted under this second: `o`
    /// ordinary, `n` normalized, `a` absolute, `s` suspended, empty for no
    /// motion. More than one letter means the second straddled a change, which
    /// is what makes a mixed sample discardable instead of quietly averaged.
    var pointerTransports = ""
    /// How long captured mouse motion took from its `NSEvent` timestamp through
    /// Serval handing it to the protocol core, over the last second.
    var inputAgeMilliseconds = 0.0
    /// The single worst event in the last second, not a percentile. A spike is
    /// one event in a few thousand, and a 95th percentile is built to hide it.
    var worstInputAgeMilliseconds = 0.0
    /// Captured mouse-move and drag events observed in the last second. Zero
    /// means there was no motion, not that input is broken.
    var inputEventsPerSecond = 0
    /// The share of mouse-motion age between the event's `NSEvent` timestamp
    /// and AppKit calling Serval's local monitor.
    var inputWaitingMilliseconds = 0.0
    /// The waiting share of the single worst event this second: the split the
    /// spike log prints, recorded so nobody has to catch the log line. Most
    /// of the worst age here means delivery stalled before Serval saw the
    /// event; little of it means the stall was inside the handler.
    var worstInputWaitingMilliseconds = 0.0
    /// The worst main-thread heartbeat stall this second, from
    /// `MainThreadStallProbe`. Climbing alongside the input waiting worsts
    /// blames the main runloop for the late deliveries.
    var mainThreadStallMilliseconds = 0.0
    /// The largest gap between two consecutively delivered input events this
    /// second. Matching the worst age means delivery truly paused; staying
    /// at a few milliseconds while an event still aged means the event
    /// carried an old timestamp, a coalescing artifact, not a stall.
    var maxDeliveryGapMilliseconds = 0.0
    /// Whether the pointer was captured at the sampling instant. Ages are
    /// only recorded while capturing, so this mostly marks which seconds the
    /// input numbers describe at all.
    var pointerCaptured = false
    /// Whether the pointer mode was relative (Game) at the sampling instant.
    /// The client-side variable that differs between a desktop wiggle and an
    /// in-game one.
    var pointerRelative = false
    /// Motion magnitude of the single worst-age event this second: large
    /// means the late event carried bunched motion, a real lurch; near zero
    /// means a stale stamp on an ordinary event.
    var worstEventDeltaMagnitude = 0.0
    /// Total motion magnitude recorded this second.
    var deltaMagnitudeTotal = 0.0
    /// Motion events this second whose `NSEvent` stamp was already old when
    /// they arrived: the macOS 26 throttle's time-travelers that jerk
    /// raw-input aim. Counted, not dropped, despite the name the counter still
    /// carries — see `countStaleMotionStraggler`, which forwards them
    /// unmodified and keeps this purely as a bout detector.
    var staleMotionDropped = 0
    /// The signed sum of every `NSEvent` mouse `deltaY` this second, and the
    /// same for every GameController mouse delta as `PointerMotionRouter`
    /// received it. Advanced Profiling only; zero otherwise.
    ///
    /// They are here to answer one question. `NSEvent.deltaY` is positive
    /// downward and Serval's whole relative path is built on that;
    /// `GCMouseInput`'s convention is not documented, so Serval's Y inversion
    /// was checked against the AppKit path over 49 seconds of motion. Both paths
    /// run on the same physical hand because the `NSEvent` monitor never stops;
    /// over a second of real motion these two sums agreeing in sign confirms the
    /// inversion and disagreeing says it is backwards.
    var appKitDeltaYSum = 0.0
    var gameControllerDeltaYSum = 0.0
    /// Which source the router was acting on at the sampling instant: `g`
    /// GameController, `a` AppKit.
    ///
    /// Read it before reading any of the input numbers above. Those all come
    /// from the `NSEvent` monitor, and while this says `g` the router discards
    /// every event they describe, so they are measuring macOS event delivery
    /// rather than the latency of anything the host received.
    var motionSource = ""
    /// Per-delta timing taken on each motion path itself, Advanced Profiling
    /// only. The path with a nonzero count is the live one.
    ///
    /// `gap` is the interval the device is delivering at and `work` is what
    /// Serval spends per delta. A 1,000 Hz mouse whose worst gap sits at one
    /// display interval is being delivered in refresh bursts, which is the
    /// thing the AppKit-only numbers could never distinguish from Serval being
    /// slow.
    var motionTiming = MotionSourceTimingSamples()
    /// Times the core logged "Control message took over 10 ms to send" this
    /// session, cumulative. Climbing during mouse bursts means the reliable
    /// control/input path stalled on the wire.
    var controlSendStalls = 0
    /// Times the core's input packet queue hit its size limit, cumulative.
    var inputQueueWarnings = 0
    /// Whether the session asked the host for HDR.
    var hdrRequested = false
    /// Whether the frames arriving resolve to HDR (Rec. 2020 PQ). A host can
    /// answer an HDR request with SDR frames; requested and active are kept
    /// apart so the overlay can say which of the two is happening.
    var hdrActive = false
    /// The extended-dynamic-range headroom of the display the stream window
    /// sits on, right now: how many times brighter than SDR white the panel
    /// can go. 1.0 is a display running SDR, where HDR frames get tone-mapped
    /// down before they reach the glass.
    var edrHeadroom = 1.0
    /// The same headroom, watched at 60 Hz rather than sampled once: its
    /// range inside this second, and how many times it moved. A spread here
    /// with a steady ``edrHeadroom`` is the display changing faster than the
    /// tape could previously see. Advanced Profiling only.
    var edrHeadroomMin = 1.0
    var edrHeadroomMax = 1.0
    var edrHeadroomChanges = 0
    /// Times the display layer's own dynamic range was seen to change, and
    /// times it was seen disagreeing with what this client last asked it for.
    /// A disagreement means something outside Serval moved it.
    var layerRangeChanges = 0
    var layerRangeDisagreements = 0
    /// The second's colour-path transitions, straight from the renderer.
    var color = ColorSample()
}

/// Owns one desktop streaming session: starting the host, running the
/// connection, holding the display awake, and tearing all of it down.
///
/// Separate from `AppModel` on purpose. That one is the host browser's state;
/// this is a session, and the decode and audio callbacks that feed it must
/// never route through a UI model.
@MainActor
@Observable
final class StreamController {
    /// Endings must go through ``end(_:)``, never assign `.ended` here
    /// directly: the durable summary record is built from what that funnel
    /// captured.
    private(set) var phase: StreamPhase = .connecting("Starting")

    /// The one way a session decides its ending. Remembers the ending for the
    /// summary record ``settle()`` files — ``phase`` itself cannot be read
    /// back for that, because a reconnect overwrites it with `.connecting`
    /// before teardown runs.
    private func end(_ ending: StreamEnding) {
        attemptEnding = ending
        phase = .ended(ending)
    }
    private(set) var statistics = StreamStatistics()
    private(set) var isPointerCaptured = false
    /// Whether this stream may hand the pointer between macOS and Windows.
    /// Stored beside the input controller's copy so SwiftUI is invalidated
    /// when the live Controls toggle changes.
    private(set) var isCursorHandoffEnabled: Bool
    /// Mirrors the custom fullscreen state for SwiftUI chrome.
    var isFullscreen = false
    /// Whether the capability observation below is already running for this
    /// stream. One is enough: it re-arms itself.
    private var isTrackingFullscreenCapability = false
    /// The session is running and a decoded frame has reached the layer.
    ///
    /// This is the one moment the window may take the stream's shape. Before
    /// it, any size is a guess about a session that can still fail. After it,
    /// the shape is settled and nothing moves the window again.
    ///
    /// The starting backdrop is deliberately not part of the answer. The whole
    /// move belongs underneath it, so what the dissolve uncovers is a window
    /// that has already finished moving.
    var isStreamEstablished: Bool {
        phase.isStreaming && hasStreamed
    }

    var canEnterFullscreen: Bool { isStreamEstablished }

    var canToggleFullscreen: Bool {
        isFullscreen || canEnterFullscreen
    }

    /// Hands the window AppKit's fullscreen affordances exactly while this
    /// stream can use them, and takes them back when it cannot.
    ///
    /// One switch drives the green button, the system View menu item, and the
    /// Globe-F that item carries: a window that cannot enter fullscreen shows
    /// none of them, so the browser keeps an ordinary zoom button and a
    /// connecting stream offers nothing to press. The window turns whatever
    /// arrives into ``toggleFullscreen()``; nothing reaches AppKit's own mode.
    ///
    /// Not while custom fullscreen is active: that mode owns the window's
    /// collection behavior and restores it on the way out.
    private func updateFullscreenCapability() {
        // Read before any early return: this is what the observation below
        // re-arms on, so a pass that never read it would stop being told.
        let allowed = canToggleFullscreen
        guard let window = presentationWindow,
              !StreamFullscreenMode.isActive(window) else { return }
        guard window.collectionBehavior.contains(.fullScreenPrimary) != allowed else {
            return
        }
        if allowed {
            window.collectionBehavior.remove(.fullScreenNone)
            window.collectionBehavior.insert(.fullScreenPrimary)
        } else {
            window.collectionBehavior.remove(.fullScreenPrimary)
            window.collectionBehavior.remove(.fullScreenAuxiliary)
            window.collectionBehavior.insert(.fullScreenNone)
        }
    }

    /// Re-arms itself after every change to what `canToggleFullscreen` reads.
    /// One observation instead of a hook in each of the phase, first-frame,
    /// backdrop and fullscreen transitions that make up the answer.
    private func trackFullscreenCapability() {
        withObservationTracking {
            updateFullscreenCapability()
        } onChange: { [weak self] in
            // `onChange` runs before the new value lands, so the next pass
            // waits a turn to read it.
            Task { @MainActor [weak self] in self?.trackFullscreenCapability() }
        }
    }

    /// A one-stream launch-mode override from automation. Nil means the
    /// window follows the saved launch mode in StreamPreferences. Keeping it
    /// on the controller avoids changing a persistent setting just to carry
    /// one App Intent parameter across the asynchronous connection startup.
    let startInFullscreen: Bool?

    /// Whether a frame has ever reached the display in this session. Set once,
    /// when the first decoded frame is handed to the display layer, and never
    /// cleared. It is what tells a first
    /// connect from a reconnect, and it is what lets the window keep the last
    /// frame on screen behind a status toast instead of blacking out for a
    /// full-screen card.
    private(set) var hasStreamed = false

    /// The user asked for this end. Set at the top of `stop`, which
    /// every user-initiated exit funnels through: Stop Streaming, the held
    /// window close, the held quit, and the status pane's own leave buttons.
    /// While it is set the window renders no status at all and the derived
    /// status can never offer a reconnect, so a deliberate exit goes straight
    /// back to the browser instead of flashing the reconnect pane on the way
    /// out. An end the host caused, graceful or not, never sets it: a
    /// login-screen switch or a dropped connection keeps its reconnect offer.
    private(set) var userRequestedEnd = false

    /// The host has stopped answering while the stream is up.
    ///
    /// Set from the core's control-stream silence watchdog, which speaks after
    /// one second without an acknowledgement, and cleared the moment the host
    /// answers again. Not a user interrupt and not an end: the connection is
    /// still live as far as the core is concerned, and it has four more seconds
    /// of retransmitting before the peer timeout ends the session. Video and
    /// audio have already stopped by then, so this is the interval where the
    /// window would otherwise show a frozen picture and say nothing.
    private(set) var isInterrupted = false

    /// Whether this session's last word about the host was that it had gone
    /// quiet: the silence watchdog spoke and the host never answered again.
    ///
    /// Read by the browser on the way back, and deliberately not cleared by
    /// teardown, unlike ``isInterrupted``. A session is a better probe than
    /// anything the host list can run: it had a control stream, and the host
    /// stopped acknowledging it. Without this the list went on showing the host
    /// as ready while a serverinfo poll spent two rounds of connect timeouts
    /// rediscovering it, which is the whole of what "the list is stale after a
    /// PC sleeps" was.
    ///
    /// Only the watchdog sets it, which is what keeps it honest. Every other
    /// way a stream dies is the host talking to us on the way out: a host that
    /// closes the session, or ends the stream over protected content, is
    /// answering perfectly well and its row should stay green.
    private(set) var hostStoppedAnswering = false

    /// The session's state in the app's one connection vocabulary, the same the
    /// host browser speaks. Derived from ``phase``, ``hasStreamed`` and
    /// ``isInterrupted``; the window renders it as a centered card before the
    /// first frame and a floating toast after.
    var status: ConnectionStatus {
        .stream(phase, hasStreamed: hasStreamed, userRequestedEnd: userRequestedEnd,
                isInterrupted: isInterrupted)
    }

    /// The diagnostic code of the ending on screen, nil while the stream is
    /// not ended. The window prints it small on the status card and toast so a
    /// user report can be matched to its line in serval.log.
    var endingCode: String? {
        if case .ended(let ending) = phase { return ending.code }
        return nil
    }

    /// A Command-Q or Command-W being held while a stream runs. Nil when
    /// nothing is held; the overlay animates from `startedAt` on the compositor.
    private(set) var hold: HoldToConfirm?

    /// The transient toasts on screen right now, in the order they arrived.
    /// The window renders them as one bottom-anchored stack, so two at once sit
    /// above each other instead of colliding. The released-pointer pill, when
    /// present, stays below all of them. Each kind keeps its own dismissal
    /// timer; one expiring does not remove the others.
    private(set) var toasts: [TransientToast] = []

    /// What the clipboard overlay is saying, or nil when it is not up.
    ///
    /// Set by the clipboard coordinator and read by ``StreamWindow``. It joins
    /// the existing overlay stack rather than opening a window of its own, so
    /// it draws over windowed and custom-fullscreen video alike and never takes
    /// focus.
    private(set) var clipboardOverlay: ClipboardOverlayState?

    /// One short-lived message over the stream. Identity is the kind, so a
    /// repeat of the same kind replaces its predecessor in place while other
    /// kinds keep their slots; the sequence number makes two shows in a row
    /// compare as different, so the second one still reads as a new toast.
    struct TransientToast: Identifiable, Equatable {
        enum Kind: Hashable {
            /// The pointer-mode override chord's confirmation.
            case pointerOverride
            /// Caracal Chat microphone mute/unmute confirmation.
            case microphone
            /// The stream is measurably struggling; the text names whose
            /// fault it is.
            case performance
            /// The stream went out over Wi-Fi with an ethernet link sitting
            /// idle.
            case wifi
            /// AWDL remains active because WiFi FastLane is not enabled for
            /// this Wi-Fi stream.
            case fastLaneDisabled
            /// macOS is reporting mouse movement at the main display's refresh
            /// rate while the stream sits on a faster one. The only fix is a
            /// macOS display setting, so this one names it.
            case mouseInputGated
        }

        var kind: Kind
        var text: String
        var sequence: Int
        var id: Kind { kind }
    }

    /// How long a shortcut has to be held before it takes effect.
    ///
    /// 1.5 seconds, down from 2.5. Action policy, not a setting and not
    /// per-binding metadata: a binding picks the chord, not whether the action
    /// is dangerous.
    static let holdDuration: TimeInterval = 1.5

    struct HoldToConfirm: Equatable {
        var action: InputActionID
        /// The chord actually bound to it, since it is rebindable.
        var chord: KeyChord?
        /// Monotonic start time shared with the compositor-driven progress bar.
        var startedAt: TimeInterval
        /// The hold lasted long enough and the action is going to happen.
        ///
        /// Chromium's `willQuit`: it says so here the moment the time is up,
        /// while the process itself waits for the keys to come up, because a
        /// quit that fires with the chord still down leaks the rest of the
        /// repeat to the app behind. So the prompt reads as done a moment
        /// before anything is. It stays on screen from here until the window
        /// goes away; clearing it at the moment of firing put the
        /// released-pointer hint up for the frame or two between teardown and
        /// the app quitting, which reads as a glitch because it is one.
        var isCommitted = false

        var label: String {
            let chordName = chord?.displayName ?? ""
            let suffix = chordName.isEmpty ? "" : " \(chordName)"
            return switch (action, isCommitted) {
            case (.stopStream, true): "Release to exit"
            case (.quitApp, true): "Release to quit"
            case (.stopStream, false), (.quitApp, false): "Hold\(suffix)"
            // Nothing else is held, so nothing else reaches this overlay.
            default: action.title
            }
        }
    }

    let host: HostRecord

    /// The layer the window puts on screen.
    var displayLayer: CALayer { video.displayLayer }

    /// The portions of this fullscreen window that lead onto another macOS
    /// display. These come from the same gate the input path asks at release.
    var cursorHandoffPassages: [CursorEdgeAlignmentGate.NormalizedPassage] {
        guard let presentationWindow else { return [] }
        return StreamFullscreenMode.cursorHandoffPassages(presentationWindow)
    }

    /// Keeps frame pacing tied to the display that actually contains the
    /// stream window. A drag between screens replaces the display link before
    /// the next frame is presented.
    func setPresentationDisplay(_ displayID: CGDirectDisplayID?) {
        video.setPresentationDisplay(displayID)
        checkMouseInputGating()
    }

    /// Warns when macOS is reporting mouse movement slower than this stream's
    /// display could carry it.
    ///
    /// macOS aligns mouse event delivery to the **main** display's refresh, not
    /// to the display the window is on, and offers no way out:
    /// `NSEvent.isMouseCoalescingEnabled = false` is already set and keeps every
    /// event, but it does not change when they are handed over. Dragging a
    /// stream onto a 240 Hz panel while the menu bar sits on a 60 Hz one
    /// therefore costs motion smoothness with nothing on screen to explain it,
    /// which is the whole reason this says so out loud.
    ///
    /// Only when the two rates actually differ. A 60 Hz stream display beside a
    /// 60 Hz main display is capped at a rate it could not have beaten anyway,
    /// and warning there would be telling the user to fix something that is
    /// costing them nothing. The same goes for a stream on the main display:
    /// there is no second rate to prefer.
    /// The refresh-rate pair the last check acted on, so an unchanged one is a
    /// no-op. Cleared with the rest of the session state so a new stream on the
    /// same displays says it again.
    private struct MouseGatingState: Equatable {
        var main: Double
        var stream: Double
    }
    private var lastMouseGatingState: MouseGatingState?

    private func checkMouseInputGating() {
        guard let streamDisplay = input.window?.screen?.displayID else { return }
        let mainDisplay = CGMainDisplayID()
        guard streamDisplay != mainDisplay,
              let streamHz = CGDisplayCopyDisplayMode(streamDisplay)?.refreshRate,
              let mainHz = CGDisplayCopyDisplayMode(mainDisplay)?.refreshRate,
              mainHz > 0, streamHz > 0 else { return }
        // A whole hertz of tolerance. Reported rates carry rounding, and 59.97
        // beside 60 is one display setup, not a gating problem.
        // Acted on only when the pair changes, so this stays idempotent and can
        // be called from any hook that might be the one that notices. Without
        // it, a caller that runs per sample would relog every second and keep
        // restarting the toast's timer, and a toast that never leaves is one
        // nobody reads.
        let state = MouseGatingState(main: mainHz, stream: streamHz)
        guard lastMouseGatingState != state else { return }
        lastMouseGatingState = state
        guard streamHz > mainHz + 1 else {
            toasts.removeAll { $0.kind == .mouseInputGated }
            return
        }
        ServalLog.failure(.inputRateGatedByMainDisplay,
                          "mouse input reported at the main display's "
                          + "\(Int(mainHz.rounded())) Hz while the stream is on a "
                          + "\(Int(streamHz.rounded())) Hz display")
        showToast(.mouseInputGated,
                  "macOS is gating mouse input to the \(Int(mainHz.rounded())) Hz "
                  + "main display. Make this display primary in System Settings.",
                  for: .seconds(8))
    }

    /// The stream's pixel dimensions, which the window is held to so the
    /// picture is never letterboxed or cropped by a drag.
    var streamSize: CGSize {
        if let pictureSize { return pictureSize }
        return negotiatedOrRequestedSize
    }

    /// The size of the picture on screen, nil until a session's first frame.
    ///
    /// The last session's size until the next session presents its first frame,
    /// so the ended card and a Reconnect in progress keep the window and the
    /// video layer fitted to the frame they are still showing. A Reconnect
    /// rebuilds the settings for the display the window is on, and reading
    /// those instead would reshape the window for a picture that does not exist
    /// yet: a stream on a laptop panel, ended by closing the lid onto an
    /// ultrawide, would show its last 2560x1664 frame boxed in an
    /// ultrawide-shaped window.
    private(set) var pictureSize: CGSize?

    private var negotiatedOrRequestedSize: CGSize {
        if let dimensions = video.negotiatedDimensions {
            return CGSize(width: dimensions.width, height: dimensions.height)
        }
        return CGSize(width: settings.width, height: settings.height)
    }

    /// A session's first frame is on screen: from here on it is the picture
    /// the window and the layer follow.
    private func pictureDidArrive() {
        hasStreamed = true
        let size = negotiatedOrRequestedSize
        if pictureSize != size { pictureSize = size }
    }

    private let video: VideoToolboxRenderer
    private let audio = AudioEngineRenderer()
    /// Caracal Chat. Built once and started only when the toggle is on, the
    /// same shape as the clipboard coordinator. Nothing it does can stop a
    /// stream: every failure inside it logs and leaves the mic off.
    private let microphone = MicrophoneStream()
    /// Serialises `microphone.start` and `microphone.stop` off the main thread.
    /// Opening a Bluetooth headset microphone can block Core Audio for several
    /// seconds while macOS renegotiates the voice profile, and stopping while an
    /// open is in flight would otherwise block on `MicrophoneCapture`'s lock.
    private let microphoneQueue = DispatchQueue(
        label: "com.rootbloader.serval.microphone.lifecycle",
        qos: .userInitiated)
    private let microphoneGeneration = MicrophoneGeneration()
    private var microphoneTask: Task<Void, Never>?
    private var microphoneWanted = false
    private let session: StreamSession
    private let input = StreamInputController()
    /// The window displaying this controller, for presentation actions that
    /// remain valid after the live session and its input monitor are gone.
    /// A disconnect keeps the status toast on this window, and Globe-F must
    /// still be able to take that window out of fullscreen.
    @ObservationIgnored private weak var presentationWindow: NSWindow?
    /// Universal Clipboard for this stream. Built only when Caracal Clipboard
    /// is on, and started and stopped with the session.
    private var clipboard: StreamClipboardCoordinator?
    private var windowCloseGuard: WindowCloseGuard?
    private weak var guardedWindow: NSWindow?
    // The six below are settled by `preparation`, when there is one, before
    // anything is sent to the host. Until then they hold the provisional plan.
    private var client: NvHTTPClient
    private var settings: StreamSettings
    /// Whether the session's bitrate came from the automatic path, where the
    /// remote 30 Mbps ceiling lives; the summary's `cap=` must not claim a
    /// hand-set remote bitrate was capped.
    private var bitrateIsAutomatic: Bool
    /// Address-based LAN/internet classification for the host connection.
    private var networkScope: NetworkScope
    /// Which configured ceiling supplied the bitrate. This can be remote for a
    /// LAN host when Away from home applies to every Wi-Fi route.
    private var bitrateScope: NetworkScope
    /// The display this attempt's settings were built for. Read again before
    /// every attempt after the first, so a Reconnect after docking or
    /// undocking asks for the display the window is on now.
    private(set) var display: StreamPreferences.StreamDisplay
    private let inputPreferences: InputPreferences

    /// What a start needs that depends on which of the host's addresses
    /// answers: the client for that address and the settings its scope implies.
    struct LaunchPlan {
        var client: NvHTTPClient
        var settings: StreamSettings
        var networkScope: NetworkScope
        var bitrateScope: NetworkScope
        var bitrateIsAutomatic: Bool
        var initialRoute: StreamRouteCheck.Route?
        var display: StreamPreferences.StreamDisplay
    }

    /// The plan the last attempt ran on.
    private var currentPlan: LaunchPlan {
        LaunchPlan(client: client, settings: settings, networkScope: networkScope,
                   bitrateScope: bitrateScope, bitrateIsAutomatic: bitrateIsAutomatic,
                   initialRoute: initialRoute, display: display)
    }

    /// Finds the plan the first attempt runs on, or nil when no address of the
    /// host answered. Run by `begin()` with the connecting screen already up.
    ///
    /// Runs with the controller already in place because nothing is on screen
    /// until a controller exists. When Connect is pressed while Caracal is
    /// restarting, the probe can wait seconds for the host to listen again.
    /// That wait happens behind the connecting screen, and a host that never
    /// answers fails there.
    private var preparation: ((StreamPreferences.StreamDisplay) async -> LaunchPlan?)?
    /// Builds the settings again for a later attempt, keeping the address the
    /// first one settled. See ``begin()``.
    private let replan: ((LaunchPlan, StreamPreferences.StreamDisplay) -> LaunchPlan)?
    /// Whether ``begin()`` has run before. The first attempt uses the display
    /// read when Connect was pressed; every later one reads it again.
    private var hasBegun = false

    private var eventTask: Task<Void, Never>?
    private var statisticsTask: Task<Void, Never>?
    private var overlayTask: Task<Void, Never>?
    /// Watches the display's EDR headroom and the layer's own dynamic range at
    /// 60 Hz, which the 1 Hz sample cannot resolve. Advanced Profiling only.
    private let displayColorProbe = DisplayColorProbe()
    /// The headroom of the screen the stream is on, and which screen that was.
    private var settledHeadroom = (display: CGDirectDisplayID(0), value: SettledHeadroom())
    private var activity: NSObjectProtocol?
    /// Foreground-grade scheduling held only while an inactive stream owns the
    /// pointer through Caracal hover capture.
    private var backgroundCaptureActivity: NSObjectProtocol?
    private var sleepObserver: (any NSObjectProtocol)?
    /// One attempt at a time. Every click of Reconnect used to start another
    /// connection on top of the one already in flight, and those raced each
    /// other through launch, cancel and the core's single-connection slot.
    private var isAttempting = false
    /// The key the host's current session was started with, so a reconnect can
    /// rejoin it instead of replacing the session.
    private var sessionKey: RemoteInputKey?
    /// The same key on disk, one entry per host. This copy is for the *next*
    /// process: an unexpected exit, a crash, a force-quit, a kill, takes
    /// ``sessionKey`` with it while the host keeps the session, and the entry
    /// written here is what lets the relaunched app rejoin that session
    /// instead of stopping it and starting over. Written beside every
    /// successful launch, erased on every deliberate end.
    private let sessionKeys = SessionKeyStore()
    private var lastFrameCount = 0
    private var lastSubmittedCount = 0
    private var lastSampleTime = ContinuousClock.now
    // Audio's cumulative counters, as they stood at the last sample. Deltas
    // rather than windowed counters on the renderer, for the reason the video
    // frame counts work this way: the render thread must not be made to reset
    // anything, and a diff taken here cannot race with it.
    private var lastAudioWritten = 0
    private var lastAudioPlayed = 0
    private var lastAudioUnderruns = 0
    private var lastAudioStarvations = 0
    private var lastAudioTrimmed = 0
    /// One stream's diagnostics: the always-on summary and, under Advanced
    /// Profiling, the per-second detail file and the stall probe. Created at
    /// sampling start, torn down at teardown.
    private var diagnostics: StreamDiagnostics?
    private var streamingSince: ContinuousClock.Instant?
    /// Wall-clock start of the current attempt, for the durable summary
    /// record. Nilled once ``settle()`` has filed that record, so each attempt
    /// files exactly one and `begin()`'s pre-flight teardown files none.
    private var attemptStartedAt: Date?
    /// When the current launch or resume request went out, for its timing
    /// line and for a failure's.
    private var requestStarted = ContinuousClock.now
    /// The ending the summary record will carry, captured by ``end(_:)`` at
    /// the moment it is decided.
    private var attemptEnding: StreamEnding?
    private let summaryStore = SessionSummaryStore()
    private var captureTask: Task<Void, Never>?
    /// The one route reading this session takes, and whatever it decides to do
    /// about it. Cancelled with the rest of the session's tasks so a reconnect
    /// cannot be handed a decision made about the connection before it.
    private var routeCheckTask: Task<Void, Never>?
    /// Asks WiFi FastLane for the radio while the stream connects. See
    /// ``suppressAWDLWhileConnecting()``.
    private var connectingSuppressionTask: Task<Void, Never>?
    /// A route sampled before launch to choose the bitrate. The connected
    /// checks consume it instead of creating a second path monitor.
    private var initialRoute: StreamRouteCheck.Route?
    private var toastTasks: [TransientToast.Kind: Task<Void, Never>] = [:]
    private var toastCount = 0

    // MARK: Performance-warning state
    //
    // The trigger table mirrors moonlight-qt's warning design: each condition
    // must hold across two consecutive 1 Hz samples (the two-window rule,
    // moonlight-qt ControlStream.c:494), the first sample after connect is
    // skipped the same way the recorder drops it, and one shared rate limit
    // keeps a marginal stream from strobing.

    /// Samples taken since the stream connected. The first covers a partial
    /// second and the keyframe ramp, so the warning logic ignores it.
    private var perfSampleCount = 0
    /// Seconds this session in which macOS delay-batched captured mouse
    /// motion heavily (stale events counted by the straggler detector).
    /// One earns the polling-rate advisory, once per bout, but only clear of
    /// ``lastSaturatedAt`` and past ``mousePollingSettleSamples``: the bout is
    /// the symptom of the input path delivering late, and a mouse outrunning it
    /// is only one of the two things that does that (moonlight-qt#1224 is the
    /// mouse case; a `WindowServer` pinned by another app is the other, and it
    /// batches every app's events at any polling rate). Thresholds desensitized
    /// deliberately: the warning is for a stream that is really struggling, not
    /// for the first held slice.
    private var stalePollingBoutSeconds = 0
    private var warnedStalePolling = false
    /// Uptime of the last delay-batching bout second. A bout arriving after
    /// ten clean seconds is a new episode, and the warning re-arms:
    /// continuous badness is told once, badness that goes away and returns
    /// is told again.
    private var lastStaleBoutAt = 0.0
    /// Uptime of the last sample this Mac was saturated in, including the
    /// skipped first one. A bout inside ``saturationMemorySeconds`` of it is
    /// the machine's fault and the polling-rate advisory stays quiet for it.
    private var lastSaturatedAt = 0.0
    /// How long a saturated second keeps explaining the batching that follows
    /// it. The late stamps arrive after the stall that held them, so this is
    /// the width of "after" and not a tolerance.
    private static let saturationMemorySeconds = 5.0
    /// Samples a stream runs before the mouse can be named. The opening seconds
    /// batch motion on every stream regardless of the mouse, so a bout inside
    /// this window says nothing about polling rate.
    private static let mousePollingSettleSamples = 5
    /// Stale-stamped motion events in one second that make it a bout. See the
    /// arithmetic in ``evaluatePerformanceWarning()``.
    private static let staleMotionBoutEvents = 16
    /// Consecutive samples where this Mac was the thing falling behind: frames
    /// standing in the client, VideoToolbox refusing the handoff, or the main
    /// thread stalled.
    private var saturationStrikes = 0
    /// Consecutive samples with the host's encode average above 15 ms.
    private var hostStrikes = 0
    /// Consecutive samples during which the core's connection status stood at
    /// poor.
    private var networkStrikes = 0
    /// The core's last `CONN_STATUS_*` report, sticky between the transition
    /// events. moonlight-common-c only emits the status when it changes, so
    /// the per-sample check reads this flag rather than waiting for a second
    /// event that never comes.
    private var hostReportsPoorConnection = false
    private var poorConnectionSince = ContinuousClock.now

    /// A burst of video loss being counted for `NET-011`.
    private struct LossEpisode {
        let start: ContinuousClock.Instant
        let base: [Int]
        var last: [Int]
        var lastMoved: ContinuousClock.Instant
        var quietSamples = 0
    }
    private var lossEpisode: LossEpisode?
    private var lastRecoveryCounts = [0, 0, 0]
    /// When the last performance toast went up. All conditions share a
    /// 20-second cooldown so they cannot take turns strobing.
    private var lastPerformanceToast: ContinuousClock.Instant?
    private static let performanceToastDuration = Duration.milliseconds(1_800)

    /// Moves file bytes for this stream: the clipboard's uploads and the Crate
    /// drive's reads share one engine. Built with the controller, but handed
    /// to the drive only once the stream is actually up.
    private var crateEngine: CrateTransfer?
    /// Set when this stream armed the Crate drive. Only a controller holding a
    /// token may disarm it.
    private var crateArmToken: Int?


    /// - Parameters:
    ///   - plan: what to start with. With a `preparation` this is provisional,
    ///     built from what was last known, and replaced before anything is sent.
    ///   - preparation: settles the real plan on the first attempt.
    ///   - replan: rebuilds the settings before each attempt after the first.
    init(host: HostRecord, plan: LaunchPlan,
         preparation: ((StreamPreferences.StreamDisplay) async -> LaunchPlan?)? = nil,
         replan: ((LaunchPlan, StreamPreferences.StreamDisplay) -> LaunchPlan)? = nil,
         startInFullscreen: Bool? = nil,
         inputPreferences: InputPreferences = .shared) {
        self.host = host
        self.client = plan.client
        self.settings = plan.settings
        self.networkScope = plan.networkScope
        self.bitrateScope = plan.bitrateScope
        self.bitrateIsAutomatic = plan.bitrateIsAutomatic
        self.initialRoute = plan.initialRoute
        self.display = plan.display
        self.preparation = preparation
        self.replan = replan
        self.startInFullscreen = startInFullscreen
        self.inputPreferences = inputPreferences
        self.isCursorHandoffEnabled = inputPreferences.caracalCursor
        // A preference rather than anything the host decides, so the
        // provisional plan's value is the final one.
        self.video = VideoToolboxRenderer(vSyncEnabled: plan.settings.vSyncEnabled,
                                          exactHDR: StreamPreferences.shared.caracalColor)
        self.session = StreamSession(video: video, audio: audio)
        // Resolved once, for this host, rather than looked up per keystroke.
        // Changing a binding mid-stream is not a case worth carrying: Settings
        // is a different window, and the stream picks the new chords up the
        // next time it starts.
        input.bindings = inputPreferences.chords(for: host.id)
        input.pointerConfiguration = inputPreferences.pointerConfiguration
        input.suppressesStartMenu = inputPreferences.suppressesStartMenu
        input.translatesEditingShortcuts = inputPreferences.caracalClipboard
        input.setCursorSyncEnabled(inputPreferences.caracalCursor)
        input.cursorSyncPacketSender = { [weak self] packet in
            _ = self?.session.sendCursorSync(packet)
        }
        input.onHoverCaptureRequest = { [weak self] in
            self?.beginCaptureFromHover()
        }
        input.onBackgroundCapturePromotionRequest = { [weak self] in
            self?.promoteBackgroundCapture()
        }
        makeClientServices()
        video.setFirstFramePresentedHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.phase.isStreaming,
                      self.video.hasPresentedFrameInCurrentSession,
                      !self.userRequestedEnd else { return }
                self.pictureDidArrive()
            }
        }
    }

    /// Replaces the provisional plan with the one `preparation` settled.
    private func apply(_ plan: LaunchPlan) {
        client = plan.client
        settings = plan.settings
        networkScope = plan.networkScope
        bitrateScope = plan.bitrateScope
        bitrateIsAutomatic = plan.bitrateIsAutomatic
        initialRoute = plan.initialRoute
        display = plan.display
        makeClientServices()
    }

    /// The screen this attempt is sized for, while it is attached. The
    /// window's own screen once it has been unplugged, which is where custom
    /// fullscreen moves a stream whose display went away.
    var targetScreen: NSScreen? {
        display.screen ?? presentationWindow?.screen ?? NSScreen.main
    }

    /// Builds the pieces that talk to the host through `client`: the clipboard
    /// coordinator and the Crate engine. Run again when
    /// `preparation` settles on a different client, before any has started.
    private func makeClientServices() {
        clipboard = nil
        crateEngine = nil
        if inputPreferences.caracalClipboard {
            // One engine, shared: the coordinator uses it for uploads, and the
            // Crate drive uses it to serve a paste.
            //
            // Kept here rather than handed to the drive now. This object is
            // constructed long before `begin()`, and `begin()` starts by
            // tearing down whatever came before — so arming at construction
            // armed it and then immediately disarmed it, one millisecond
            // apart, leaving every offered file with no engine to fetch it. The coordinator survived that only because its own
            // `stop()` is a no-op before it has started.
            let crate = CrateTransfer(transport: client,
                                      rateMbps: inputPreferences.crateCeilingMbps)
            crateEngine = crate
            let coordinator = StreamClipboardCoordinator(
                transport: client,
                pasteboard: SystemClipboardPasteboard(),
                sourceName: Self.macName(),
                // The other end, by the name this host is saved under. The
                // pill names whichever machine the item actually came from.
                hostName: host.name,
                // Without this the coordinator has no way to move bytes, and
                // every file payload is silently ignored: the branch that
                // notices a copied file requires it, and an arriving file item
                // just advances the poll cursor.
                crate: crate,
                // Puts a copied Windows file on the Crate drive rather than
                // downloading it. With the drive switched off, which is the
                // state every Mac starts in, the clipboard carries text only.
                offering: CrateDrive.shared)
            coordinator.onOverlayChange = { [weak self] overlay in
                self?.clipboardOverlay = overlay
            }
            coordinator.onInjectPaste = { [weak self] in
                self?.input.injectClipboardPaste()
            }
            // A closure rather than a reference, so the event path reads one
            // captured object and never walks back through the controller.
            input.clipboardPasteDecision = { [weak coordinator] in
                coordinator?.requestPaste() ?? .sendNow
            }
            clipboard = coordinator
        }
    }

    // MARK: - Running

    /// Starts or resumes the desktop session on the host, then connects.
    /// The only way a session is started, whether it is the first attempt or a
    /// reconnect.
    ///
    /// Every piece of host-state recovery used to live on the retry path,
    /// which is precisely why the first launch after opening the app failed
    /// and the immediate retry worked: the first attempt decided whether to
    /// resume from a cached serverinfo that was minutes old, and never dealt
    /// with a session the host was still holding.
    func begin() async {
        guard !isAttempting else { return }
        isAttempting = true
        defer { isAttempting = false }

        // A fresh attempt is a fresh question; only its own stop may answer it.
        userRequestedEnd = false
        // Including what the last attempt learned about the host. A reconnect
        // that works says more about it than the drop that preceded it.
        hostStoppedAnswering = false

        // A reconnect first has to finish dismantling the session the host
        // ended. Publish that wait before suspending so the ended card and its
        // Reconnect button respond immediately instead of lingering until the
        // core is ready to start again.
        if hasStreamed {
            phase = .connecting("Waiting for Host")
        }

        await teardown()

        // The display is part of the question too. The first attempt keeps
        // the one read when Connect was pressed. A later one reads it again,
        // because the window may be on a different display by now: docking
        // or undocking and pressing Reconnect is how a stream picks up the new
        // display's shape.
        let attemptDisplay = hasBegun ? StreamPreferences.shared.streamDisplay() : display
        hasBegun = true

        // The first attempt finds out which address answers with the connecting
        // screen already up. See `preparation`. Kept after a miss, so Reconnect
        // asks every address again rather than reusing the provisional plan.
        if let preparation {
            phase = .connecting("Waiting for \(host.name)")
            let plan = await preparation(attemptDisplay)
            if attemptWasStopped { return }
            guard let plan else {
                let message = """
                    \(host.name) did not answer at any of its addresses. Check that \
                    the PC is awake and that Caracal is running.
                    """
                ServalLog.failure(.startFailed, "Could not start Desktop: \(message)")
                // Nothing reached the host, so whatever session it holds is
                // left as it is, the same as an unreachable launch.
                finish(with: StreamEnding(title: "Could not start Desktop",
                                          message: message,
                                          canReconnect: true,
                                          isFailure: true,
                                          code: DiagnosticCode.startFailed.rawValue),
                       keepingSession: true)
                return
            }
            self.preparation = nil
            apply(plan)
        } else if let replan {
            // Same client and scope, so nothing that talks to the host is
            // rebuilt: only what the settings and the display decide.
            let plan = replan(currentPlan, attemptDisplay)
            settings = plan.settings
            bitrateIsAutomatic = plan.bitrateIsAutomatic
            display = plan.display
        }

        // A reconnect usually follows a drop, and a drop is often the path
        // changing under the stream. Nothing opened before it is worth reusing.
        await client.dropPooledConnections()

        // Live state, not a snapshot. A session can start or stop without
        // telling this client.
        let asked = ContinuousClock.now
        let info: ServerInfo?
        do {
            info = try await client.serverInfo()
        } catch {
            info = nil
            ServalLog.event(.hostRequest,
                            "serverinfo failed after \(Self.milliseconds(since: asked)) ms "
                            + "(\(Self.describe(error, host: host))); launching fresh")
        }
        // Stop can land during any of the awaits above, and each can take
        // seconds (the serverinfo ceiling alone is ten). Nothing may reach the
        // host past this point for an attempt that has been stopped: a launch
        // here starts the PC's desktop and capture, and `closeLateSession`
        // would then have to tear down what the user already walked away from.
        // Only `userRequestedEnd` is tested. `phase` can still read `.ended`
        // from the attempt before this one, which is a Reconnect, not a Stop.
        if userRequestedEnd { return }
        let sessionActive = info?.sessionActive ?? false
        if info != nil {
            let heldKey = sessionKey != nil ? "memory"
                : (await sessionKeys.key(for: host.id) != nil ? "disk" : "none")
            let plan = !sessionActive ? "launching fresh"
                : (heldKey == "none" ? "stopping it, then launching fresh" : "resuming")
            ServalLog.event(.hostRequest,
                            "serverinfo answered in \(Self.milliseconds(since: asked)) ms: "
                            + "session active=\(sessionActive), key=\(heldKey); \(plan)")
        }

        // The host answered and is holding nothing, so no key can rejoin
        // anything: drop whatever an earlier launch wrote down. Only on an
        // answer. A host that did not answer may be asleep with its session
        // intact, and that key is the one most worth keeping.
        if info != nil, !sessionActive {
            await sessionKeys.forget(for: host.id)
        }

        // Resume only when the host is holding a session started with a key
        // this client still has.
        //
        // RTSP is encrypted with `remoteInputAesKey`, which is the `rikey` the
        // launch carried, and the core decrypts every response with it. Joining
        // a session started under a key we do not have can only produce
        // "Failed to decrypt RTSP response", which is the loop this got stuck
        // in. A session whose key cannot be found gets stopped first.
        if sessionActive, let key = sessionKey {
            await start(resuming: true, key: key)
            return
        }

        // No key in memory, but a previous launch wrote one down before it
        // died: an unexpected quit, a crash, or a kill mid-stream. Rejoin the
        // session rather than replacing it, which is both faster and keeps
        // whatever the host's desktop has open. A key that turns out to be
        // stale, the session actually belonging to another client, fails one
        // connect; that failure runs through `abandonAttempt`, which erases
        // the key and stops the session, so the attempt after starts clean.
        if sessionActive, let key = await sessionKeys.key(for: host.id) {
            await start(resuming: true, key: key, keyRecoveredFromDisk: true)
            return
        }

        if sessionActive {
            phase = .connecting("Stopping the session on \(host.name)")
            let cancelled = ContinuousClock.now
            do {
                _ = try await client.cancel()
                ServalLog.event(.hostRequest,
                                "cancel answered in \(Self.milliseconds(since: cancelled)) ms")
            } catch {
                ServalLog.event(.hostRequest,
                                "cancel failed after \(Self.milliseconds(since: cancelled)) ms: "
                                + Self.describe(error, host: host))
            }
            await waitForHostToBecomeIdle()
            if userRequestedEnd { return }
        }
        await start(resuming: false, key: .random())
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return Int(elapsed.components.seconds * 1000
            + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func start(resuming: Bool, key: RemoteInputKey,
                       keyRecoveredFromDisk: Bool = false) async {
        // The last gap before the host is asked for anything; the key lookups
        // that precede this are actor hops a Stop can land in.
        guard !userRequestedEnd else { return }
        openSessionLog(resuming: resuming, keyRecoveredFromDisk: keyRecoveredFromDisk)
        phase = .connecting(resuming ? "Reconnecting to \(host.name)" : "Starting Desktop")
        suppressAWDLWhileConnecting()

        do {
            // sops on: the host changes its own desktop mode to match the size
            // we asked for, so it captures at that size instead of resampling a
            // mismatched desktop before it encodes. That host-side resample was
            // the other half of the soft-picture defect, invisible from here.
            // The cost is the host's desktop resizing for the length of the
            // session, which is the accepted trade.
            let whiteLevel = StreamPreferences.shared.caracalColorWhiteLevel(
                requestsHDR: settings.requestsHDR)
            let request = LaunchRequest(settings: settings, remoteInputKey: key,
                                        optimizeGameSettings: true,
                                        sdrWhiteLevelNits: whiteLevel,
                                        hdrPeakNits: whiteLevel == nil ? nil : await displayPeakNits())
            // Never the query itself: it carries the RTSP key.
            requestStarted = .now
            let reply = resuming
                ? try await client.resume(queryItems: request.resumeQueryItems)
                : try await client.launch(queryItems: request.queryItems)
            ServalLog.event(.hostRequest,
                            "\(resuming ? "resume" : "launch") answered in "
                            + "\(Self.milliseconds(since: requestStarted)) ms")

            // The launch carries a 60-second timeout, and Stop can arrive
            // while it is still out.
            if attemptWasStopped {
                await closeLateSession()
                return
            }

            // The host is holding a session under this key from here on,
            // whatever happens next, so both copies are taken now, before
            // anything else can fail. The memory copy is what lets this
            // controller's own reconnect resume the session rather than
            // replace it (the host decrypts RTSP with this key); the disk
            // copy is what lets the process after an unexpected exit do the
            // same.
            sessionKey = key
            await sessionKeys.remember(key, for: host.id)

            phase = .connecting("Connecting to \(host.name)")
            let info = try await client.serverInfo()
            if attemptWasStopped {
                await closeLateSession()
                return
            }
            // The address the requests above went to, which is the one the
            // launch probe heard answer. `host` is the record as it stood when
            // Connect was pressed, so its preferred address can be one that
            // has since stopped answering (a new lease, a different network):
            // the launch succeeded there and the core then dialed the old one.
            let target = StreamTarget(address: client.address.host,
                                      appVersion: info.appVersion,
                                      gfeVersion: info.gfeVersion,
                                      rtspSessionUrl: reply["sessionUrl0"],
                                      serverCodecModeSupport: info.serverCodecModeSupport)

            observeEvents()
            try await session.start(target: target, settings: settings, remoteInputKey: key)
        } catch {
            // Stop interrupts a connect still inside `LiStartConnection`, and
            // the core reports an interrupted connect as a failed start. Stop
            // already owns the ending, the teardown and the host's session.
            // A failure ending and a second cancel from here replaced
            // "Stopped streaming" and logged an error for something the user
            // asked for.
            if userRequestedEnd {
                ServalLog.event(.hostRequest,
                                "start interrupted by Stop after "
                                + "\(Self.milliseconds(since: requestStarted)) ms: "
                                + Self.describe(error, host: host))
                return
            }
            let message = Self.describe(error, host: host)
            // The host refusing because it is mid-session is its own condition
            // with its own fix (Reconnect stops the active session), so it gets
            // its own code rather than hiding inside the generic start failure.
            let code: DiagnosticCode = Self.isHostBusy(error) ? .hostBusy : .startFailed
            ServalLog.failure(code, "Could not start Desktop after "
                              + "\(Self.milliseconds(since: requestStarted)) ms: "
                              + "\(message) [\(String(describing: error))]")
            // A host that never answered has not changed: whatever session it
            // holds, and whatever key that session was built on, are as they
            // were, and a cancel could not reach it either. Keep the key, so
            // the attempt after the host comes back, from this process or the
            // next one, can still rejoin. Erasing it here is what used to turn
            // one unanswered moment, a sleeping PC, a Reconnect clicked too
            // early, into stopping the session and starting over. Every other
            // failure is the host talking, and keeps the abandon path: the
            // session is stopped and the key erased with it.
            var hostNeverAnswered = false
            if case NvHTTPError.unreachable = error { hostNeverAnswered = true }
            finish(with: StreamEnding(
                title: "Could not start Desktop",
                message: message,
                canReconnect: true,
                isFailure: true,
                code: code.rawValue),
                keepingSession: hostNeverAnswered)
        }
    }

    /// Ends the session. Every way the user leaves a stream, closing the
    /// window, quitting Serval, or Stop Streaming, passes
    /// `stopHostSession: true`, so the host is free rather than left in the
    /// running-but-disconnected state Serval used to keep.
    /// `false` remains for a session the host itself already ended, where a
    /// cancel would only error; recovery from a transient drop reconnects
    /// rather than stopping, so it never arrives here with `false`.
    ///
    /// Returns as soon as the browser can be back on screen. The visible part
    /// of the teardown is done by then; the rest runs on the returned task.
    /// Joining the core's threads and waiting on the host's cancel used to sit
    /// between the click and the browser, which reads as the app hanging on the
    /// way out. A caller that genuinely cannot outlive the session, app
    /// termination being the one, awaits the task. The browser does not, and
    /// holds the *next* launch behind it instead, where the wait disappears
    /// into a connect that was always going to take seconds.
    @discardableResult
    func stop(stopHostSession: Bool) -> Task<Void, Never> {
        // Before any teardown state change, so nothing that renders between
        // here and the browser's return can offer a reconnect.
        userRequestedEnd = true
        relinquishUI()
        ServalLog.event(.sessionEnd, stopHostSession
            ? "Stopped streaming Desktop; the session was closed on \(host.name)"
            : "Stopped streaming Desktop; the session is still active on \(host.name)")
        end(StreamEnding(title: "Stopped streaming",
                         message: stopHostSession
                             ? "The desktop session was closed on \(host.name)."
                             : "The desktop session is still active on \(host.name).",
                         canReconnect: !stopHostSession,
                         code: DiagnosticCode.sessionEnd.rawValue))
        // Retains the controller until it finishes, which is the point: the
        // browser drops its reference the moment this returns, and the session
        // still has a log to flush and a core to shut down.
        return Task { [self] in
            await settle()
            if stopHostSession {
                // A deliberate end finishes the session even if the cancel
                // below never lands on the host: the next launch must start
                // fresh, not rejoin a session the user chose to close. This
                // is the one place the erase precedes the outcome on purpose.
                await sessionKeys.forget(for: host.id)
                await closeHostSession()
            }
        }
    }

    /// Tells the host to drop the session, presumptively: the cancel request
    /// is dispatched, but teardown never blocks waiting for the reply.
    ///
    /// `/cancel` carries the 60-second launch timeout, since starting a session is
    /// slow to answer, and awaiting that whole timeout is what hung a quit when
    /// the host had gone away. Put the PC to sleep mid-stream, then quit Serval,
    /// and teardown and the app's own termination stalled behind a request no
    /// one was ever going to answer. So the request is raced against a short
    /// deadline: a live host acknowledges well inside it and the outcome is
    /// unchanged, and a host that never answers is left to Sunshine's own idle
    /// timeout, the same result a force-quit already produces. Cancelling the
    /// loser aborts the wait, not the request, which URLSession has already put
    /// on the wire.
    private func closeHostSession() async {
        let client = self.client
        let started = ContinuousClock.now
        // nil: the deadline won. Otherwise the cancel's own outcome.
        let outcome = await withTaskGroup(of: String?.self) { group -> String? in
            group.addTask {
                do {
                    _ = try await client.cancel()
                    return "answered"
                } catch {
                    return "failed (\(error.localizedDescription))"
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(1500))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // After the session log has closed, so this lands in serval.log.
        ServalLog.event(.hostRequest, outcome.map {
            "cancel \($0) in \(Self.milliseconds(since: started)) ms"
        } ?? "cancel not answered within 1.5 s; it may still arrive, or never have been sent")
    }

    /// Whether this attempt has been stopped while `start` was waiting on the
    /// host.
    private var attemptWasStopped: Bool { userRequestedEnd || phase.isEnded }

    /// Closes the session a launch or resume opened after this attempt was
    /// stopped, instead of connecting to it.
    ///
    /// A stop's cancel gives up at its 1.5-second deadline, so it never reaches
    /// a host that has not finished TLS by then. The launch can still answer
    /// after that, and carrying on would write the key back to disk, start the
    /// core, and drop it at once. The host would keep Desktop running until its
    /// ping timeout ten seconds on, and the next Reconnect could resume into
    /// that session just as the host stopped it. The host has only just
    /// answered, so a cancel sent now reaches it.
    private func closeLateSession() async {
        sessionKey = nil
        await sessionKeys.forget(for: host.id)
        ServalLog.event(.sessionEnd,
                        "\(host.name) answered after the start was stopped; closing the session it opened")
        await closeHostSession()
    }

    private func observeEvents() {
        eventTask?.cancel()
        let events = session.makeEvents()
        eventTask = Task { [weak self] in
            for await event in events {
                await self?.handle(event)
            }
        }
    }

    private func handle(_ event: SessionEvent) async {
        switch event {
        case .stageStarting(let stage):
            if case .connecting = phase { phase = .connecting(stage) }
        case .connected:
            // `LiInterruptConnection()` is asynchronous. A cancel during the
            // final startup stage can still leave `connectionStarted` queued,
            // but an ended controller must not come back to life and suppress
            // AWDL after teardown has already restored it.
            guard !userRequestedEnd, !phase.isEnded else { return }
            phase = .streaming
            input.cursorSyncTransportBecameReady()
            // Video can finish decoding during the tail of connection setup.
            // If it did, the presentation callback deliberately waited for
            // this phase rather than turning a first connection into a
            // reconnect for a fraction of a second.
            if video.hasPresentedFrameInCurrentSession {
                pictureDidArrive()
            }
            beginCapture()
            // Baselines for both clipboards are taken here, once the stream is
            // actually up. Neither side is overwritten with what it held before
            // the stream; the next copy after this is the first thing to cross.
            clipboard?.start()
            // Caracal Chat, if it is on for this host. Started here rather than
            // during connect so a microphone that will not open cannot delay
            // or fail a stream that is otherwise fine.
            if StreamPreferences.shared.caracalMic {
                startMicrophone()
            }
            // Armed with the clipboard session, and torn down with it. Pairing
            // it with the coordinator's own start is what keeps the two from
            // drifting apart across a reconnect.
            if let crateEngine {
                // The token proves this controller owns the drive, so its own
                // teardown cannot clear a later stream's copies.
                crateArmToken = CrateDrive.shared.start(crate: crateEngine)
            }
            holdDisplayAwake()
            watchForSleep()
            startSamplingStatistics()
            checkStreamRoute()
        case .cursorSync(let packet):
            input.receiveCursorSyncPacket(packet)
        case .interrupted:
            // Published straight through. The window has the last decoded frame
            // on screen and no other way to know it has stopped moving: every
            // number the 1 Hz sampler reads goes flat at the same moment, and
            // waiting a sample to notice would spend a fifth of the time the
            // core allows before it ends the session outright.
            guard !isInterrupted else { break }
            isInterrupted = true
            hostStoppedAnswering = true
            ServalLog.event(.connectionInterrupted,
                            "\(host.name) stopped answering; the picture is frozen while the core retries")
        case .resumed:
            guard isInterrupted else { break }
            isInterrupted = false
            hostStoppedAnswering = false
            ServalLog.event(.connectionInterrupted, "\(host.name) is answering again")
        case .terminated(let reason):
            // The bridge reports its own teardown as a graceful end too. When
            // this stream has already ended here (Stop, sleep, a failed
            // connect), that report is not the host closing anything, and
            // acting on it replaced the real ending and logged `SES-020`.
            guard !userRequestedEnd, !phase.isEnded else { break }
            switch reason {
            case .graceful:
                // Published before the await, not after. Everything that asks
                // whether a stream is running reads this phase: the window
                // configurator's attach, which re-installs the input hooks, and
                // the foreground capture that follows them. `teardown()`
                // suspends, and a SwiftUI update landing in that suspension
                // used to find a phase that still said `.streaming` twelve
                // milliseconds after the pointer had been handed back. The
                // window re-attached, capture started again for a session that
                // was already gone, and the acquire it sent went unanswered for
                // 400 ms before the timeout engaged capture anyway, which left
                // the cursor hidden over the reconnect card.
                end(StreamEnding(title: "The stream ended",
                                 message: "\(host.name) closed the session.",
                                 canReconnect: true,
                                 code: DiagnosticCode.terminated.rawValue))
                await teardown()
                // The host closed the session, so the session and the key it
                // was built on are dead. Clearing the key is what makes
                // Reconnect start fresh instead of trying to resume a session
                // that no longer exists. Without this, logging in on the host
                // (which ends the stream and switches the Windows session, yet
                // still reports a session active) sent begin() down the
                // resume path with a stale key, straight into the "Failed to
                // decrypt RTSP response" loop this key guards against: Reconnect
                // hung, and the host looked unreachable afterward. A transient
                // drop is an error, not graceful, so it keeps its key and still
                // resumes. Both copies go: the disk one would otherwise hand
                // this same dead key to the next launch of the app.
                sessionKey = nil
                await sessionKeys.forget(for: host.id)
                ServalLog.event(.terminated, "The stream ended: \(host.name) closed the session")
            case .error(let code, let message):
                ServalLog.failure(.terminated,
                                "The stream stopped: \(host.name) stopped responding [core \(code) \(message)]")
                // A session that never started streaming is not one to resume,
                // so the answer to that has to be read before the phase says
                // the stream is over.
                let wasStreaming = phase.isStreaming
                end(StreamEnding(
                    title: "The stream stopped",
                    message: "\(host.name) stopped responding. The desktop session may still be active, so reconnecting can pick it up.",
                    canReconnect: true,
                    isFailure: true,
                    code: DiagnosticCode.terminated.rawValue))
                if wasStreaming {
                    await teardown()
                } else {
                    await abandonAttempt()
                }
            }
        case .stageFailed(let stage, let code):
            // Stop interrupts a connect, and the core reports the stage it was
            // in as failed. Stop owns the ending and the host's session, so
            // this would replace "Stopped streaming" and send a second cancel.
            guard !userRequestedEnd else { break }
            ServalLog.failure(.terminated,
                            "Could not connect to \(host.name): failed at \(stage) [core error \(code)]")
            end(StreamEnding(
                title: "Could not connect to \(host.name)",
                message: "The connection failed at \(stage) with error \(code). Check that the desktop session is still active and that nothing else is streaming from that machine.",
                canReconnect: true,
                isFailure: true,
                code: DiagnosticCode.terminated.rawValue))
            await abandonAttempt()
        case .log(let message):
            // The session's own words about what went wrong. Dropping these is
            // how an audio failure became a silent one.
            ServalLog.event(.sessionStage, message)
        case .statusUpdate(let status):
            // The core's read of packet loss, moonlight-qt's CONN_STATUS_POOR.
            // It arrives on transitions only, so the flag holds the level and
            // the 1 Hz sampler turns it into the network row of the
            // performance warning.
            let wasPoor = hostReportsPoorConnection
            hostReportsPoorConnection = status == .poorConnection
            if status == .poorConnection, !wasPoor {
                poorConnectionSince = .now
                ServalLog.event(.poorConnection, "the host reports a poor connection")
            } else if status != .poorConnection, wasPoor {
                ServalLog.event(.poorConnection, "the connection is okay again after "
                                + "\(Self.milliseconds(since: poorConnectionSince) / 1000) s")
            }
        case .stageComplete:
            break
        }
    }

    /// Waits for the host to finish closing its desktop session.
    ///
    /// `/cancel` returns as soon as the host has accepted the request, not
    /// when the session is gone, and a launch issued in that gap is refused.
    /// Retrying by hand until the
    /// timing happens to work is what this replaces. Bounded, and tied to a
    /// user action rather than running in the background: an idle Serval still
    /// polls nothing.
    private func waitForHostToBecomeIdle() async {
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .seconds(15))
        var polls = 0
        while ContinuousClock.now < deadline {
            // The wait runs to fifteen seconds, and a Stop during it must not
            // sit it out.
            if userRequestedEnd { return }
            polls += 1
            let info: ServerInfo
            do {
                info = try await client.serverInfo()
            } catch {
                ServalLog.failure(.hostBusy, "\(host.name) stopped answering while its session closed: "
                                  + Self.describe(error, host: host))
                return
            }
            if !info.sessionActive {
                ServalLog.event(.hostRequest, "session closed after \(Self.milliseconds(since: started)) ms, "
                                + "\(polls) check(s)")
                return
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
        ServalLog.failure(.hostBusy, "\(host.name) still reports an active session 15 s after cancel")
    }

    /// The host refusing a launch because it already has a session.
    static func isHostBusy(_ error: any Error) -> Bool {
        if case NvHTTPError.serverError(_, let message?) = error {
            return message.localizedCaseInsensitiveContains("already running")
                || message.localizedCaseInsensitiveContains("already active")
        }
        return false
    }

    /// Host errors that mean something specific during a launch, so the user
    /// is not shown a bare status code for a situation with an obvious fix.
    static func describe(_ error: any Error, host: HostRecord) -> String {
        if isHostBusy(error) {
            return """
                \(host.name) already has a desktop session. Reconnect will stop \
                that session and start a new one.
                """
        }
        return AppModel.describe(error, host: host)
    }

    /// - Parameter keepingSession: the failure never reached the host, so the
    ///   session it may be holding, and the keys that can rejoin it, are left
    ///   exactly as they are: local teardown only. False abandons, which stops
    ///   the host's session and erases both keys.
    private func finish(with ending: StreamEnding, keepingSession: Bool = false) {
        end(ending)
        Task { [weak self] in
            if keepingSession {
                await self?.teardown()
            } else {
                await self?.abandonAttempt()
            }
        }
    }

    /// Tears down locally *and* tells the host to drop the session.
    ///
    /// A connect that never reached `.streaming` leaves Sunshine holding an
    /// desktop session, and the key that session was built on dies with
    /// the attempt. Leaving it there is what the next launch collides with:
    /// an active-session response, followed by a resume that
    /// cannot decrypt anything.
    ///
    /// The cancel is presumptive for the same reason ``closeHostSession``'s is,
    /// and more so: this runs precisely when the host has stopped answering,
    /// and `/cancel` carries the 60-second launch timeout. Two of the three
    /// callers set `.ended` only once this returns, so awaiting the whole
    /// timeout left the window on "Connecting…" for a full minute after a
    /// connect to a sleeping PC failed.
    private func abandonAttempt() async {
        await teardown()
        sessionKey = nil
        // The disk copy goes too: the session it names is being stopped on
        // the line below, and a later launch must not try to rejoin it.
        await sessionKeys.forget(for: host.id)
        await closeHostSession()
    }

    // MARK: - Pointer

    func beginCapture() {
        guard phase.isStreaming else { return }
        input.onCaptureChange = { [weak self] capturing in
            self?.pointerCaptureDidChange(capturing)
        }
        input.startCapture()
    }

    /// AppKit's active-always tracking reports hover while another window owns
    /// focus. Start the pointer-only acquisition without activating, keying, or
    /// ordering the stream window.
    private func beginCaptureFromHover() {
        guard phase.isStreaming,
              inputPreferences.caracalCursor,
              NSEvent.pressedMouseButtons == 0 else { return }
        let window = input.windowProvider?() ?? input.window
        if !NSApp.isActive || window?.isKeyWindow != true {
            beginBackgroundCaptureActivity()
        }
        input.onCaptureChange = { [weak self] capturing in
            self?.pointerCaptureDidChange(capturing)
        }
        input.startCaptureFromHover()
    }

    private func pointerCaptureDidChange(_ capturing: Bool) {
        isPointerCaptured = capturing
        if !capturing { endBackgroundCaptureActivity() }
    }

    /// A click turns pointer-only background ownership into the same focused
    /// capture a click on an uncaptured stream would start.
    private func promoteBackgroundCapture() {
        guard phase.isStreaming,
              let window = input.windowProvider?() ?? input.window else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        if let content = window.contentView {
            window.makeFirstResponder(Self.videoView(in: content) ?? content)
        }
        endBackgroundCaptureActivity()
    }

    @discardableResult
    func updatePointerHover(inside: Bool,
                            streamIsFrontmost: Bool) -> Bool {
        input.updatePointerHover(inside: inside,
                                 streamIsFrontmost: streamIsFrontmost)
    }

    // MARK: - Clipboard

    /// The Edit menu's Copy, Cut, Paste, Undo and Redo, for the case where
    /// AppKit matches the key equivalent before Serval's event monitor sees it.
    ///
    /// The input controller owns the de-duplication, so this can be answered
    /// unconditionally: it performs the operation only if the captured route
    /// did not already act on the same keystroke, and does nothing at all when
    /// capture is off, where the shortcut belongs to macOS.
    func performEditingShortcut(_ operation: EditingShortcut.Operation) {
        guard phase.isStreaming else { return }
        input.performEditingShortcut(operation,
                                     eventTimestamp: NSApp.currentEvent?.timestamp)
    }

    func handleTrackpadTouches(_ samples: [TrackpadTouchSample]) {
        input.handleTrackpadTouches(samples)
    }

    func cancelAllTrackpadTouches() {
        input.cancelAllTrackpadTouches()
    }

    /// Turns a held chord into a confirmed action, or into nothing.
    ///
    /// Leaving the stream and quitting are not undoable and both sit next to
    /// chords a game uses, so while a stream runs the keystroke alone does
    /// nothing and the hold is what counts.
    ///
    /// ``KeyHold/waitOut(keyCode:for:onProgress:)`` blocks until the key is
    /// physically up, so this returns only once there is an answer. That is
    /// what keeps the rest of a held Command-Q from reaching the app behind
    /// Serval, and it is the whole reason the arming and key-up matching that
    /// used to live here is gone.
    private func held(_ action: InputActionID, keyCode: UInt16) {
        // One at a time. The monitor already swallows the auto-repeat, and this
        // is what stops a second way in from starting a hold on top of a hold.
        guard hold == nil else { return }

        let chord = chord(for: action)
        let startedAt = ProcessInfo.processInfo.systemUptime
        hold = HoldToConfirm(action: action, chord: chord, startedAt: startedAt)
        let confirmed = KeyHold.waitOut(keyCode: keyCode, for: Self.holdDuration) { progress in
            // Core Animation advances the visible edge independently. Publish
            // only the endpoint that changes the words, symbol, and colour;
            // 60 observable writes a second made the old SwiftUI width stutter.
            guard progress >= 1, hold?.isCommitted != true else { return }
            hold = HoldToConfirm(action: action, chord: chord,
                                 startedAt: startedAt, isCommitted: true)
        }
        guard confirmed, phase.isStreaming else {
            hold = nil
            return
        }
        perform(action)
    }

    /// The chord bound to an action for this host, so the prompt names the key
    /// actually being held rather than the one that shipped.
    private func chord(for action: InputActionID) -> KeyChord? {
        input.bindings[action]
    }

    /// The clipboard overlay uses the computer's sharing name when available
    /// and falls back to the system hostname.
    private static func macName() -> String {
        if let name = Host.current().localizedName, !name.isEmpty { return name }
        return ProcessInfo.processInfo.hostName
    }

    /// Takes the pointer on the first main-actor turn after AppKit says its
    /// fullscreen transition finished. The yield keeps cursor association out
    /// of the notification's final window-server flush without adding a timer.
    private func captureAfterTransition() {
        captureTask?.cancel()
        captureTask = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, phase.isStreaming else { return }
            if let window = input.window, let content = window.contentView {
                window.makeFirstResponder(Self.videoView(in: content) ?? content)
            }
            beginCapture()
        }
    }

    /// Finds the video view so the keyboard focus can be put on it.
    private static func videoView(in view: NSView) -> NSView? {
        if view.acceptsFirstResponder, !(view is NSVisualEffectView) { return view }
        for child in view.subviews {
            if let found = videoView(in: child) { return found }
        }
        return nil
    }

    private func perform(_ action: InputActionID) {
        switch action {
        case .quitApp:
            quitAfterStopping()
        case .stopStream:
            onHoldStopStream?()
        case .releaseCapture, .overridePointerMode:
            // Not held actions, and the controller never reports them here.
            break
        }
    }

    /// Ends the session, then quits.
    ///
    /// Quitting the app is leaving the stream, so the host session goes with
    /// it. This is the graceful path that has time to send the cancel; a
    /// force-quit is the one case a stock host is left running, which is
    /// accepted. The one caller that awaits the teardown rather than leaving it
    /// to run: there is no "after this" for a process about to terminate.
    private func quitAfterStopping() {
        Task {
            await stop(stopHostSession: true).value
            // The phase is no longer streaming, so ``AppDelegate/deferQuit``
            // lets this one through.
            NSApp.terminate(nil)
        }
    }

    /// Puts a toast up for `duration`, then takes it down. A toast of the
    /// same kind inside that window replaces the text and restarts the clock;
    /// a different kind joins the stack and keeps its own clock, so one
    /// expiring never cuts another short.
    private func showToast(_ kind: TransientToast.Kind, _ text: String,
                           for duration: Duration) {
        toastCount += 1
        let toast = TransientToast(kind: kind, text: text, sequence: toastCount)
        if let index = toasts.firstIndex(where: { $0.kind == kind }) {
            toasts[index] = toast
        } else {
            toasts.append(toast)
        }
        toastTasks[kind]?.cancel()
        toastTasks[kind] = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            toasts.removeAll { $0.kind == kind }
            toastTasks[kind] = nil
        }
    }

    // MARK: - Performance warning

    /// Runs the trigger table against the sample just taken, and shows a short
    /// toast naming whose fault the trouble is: this Mac when it cannot keep up
    /// with frames that arrived on time (`PERF-002`), the PC when its encode
    /// average crosses 15 ms (`hostSlow` below, `PERF-001`), the network when
    /// the core reports the loss moonlight-qt would warn on (`PERF-001`), and
    /// the mouse's polling rate only when motion batches while none of the
    /// above is true (`PERF-003`).
    ///
    /// Order matters and saturation goes first. Every other trigger here is
    /// downstream of a pinned machine: a Mac that cannot decode on time also
    /// delivers input late, so a table that checked the mouse first would tell
    /// the user to change a setting that was never the cause.
    ///
    /// There is deliberately no renderer-depth trigger. `maxInFlightFrames` is
    /// the depth at which `submit` *refuses* a frame, not a health line, and
    /// the depth is recorded on the grow side, so a reading of 2 against the
    /// ceiling of 3 means only that a second frame was handed to VideoToolbox
    /// while the first was still decoding. That is the standing depth the
    /// asynchronous decoder is built to hold; the ceiling itself is 3 rather
    /// than 2 precisely so that depth stays available. A trigger at
    /// `maxInFlightFrames - 1` fired five times across 305 sampled seconds of a
    /// session that shed no frames at all, each time for two consecutive
    /// seconds that touched depth 2 while panning. Depth is still taped as `q`
    /// and `qW` for reading after the fact, which is the right home for it: it
    /// is a number about the pipeline, not a fault a user can act on.
    ///
    /// The saturation trigger reads each second's mean, not its worst frame.
    /// Reading `worstClientMilliseconds` would let one late frame in each of
    /// two adjacent seconds blame this Mac: two isolated hiccups, not a backlog
    /// anyone felt. The mean only crosses two frame intervals when the typical
    /// frame that second waited that long inside this Mac, so two strikes mean
    /// the pipeline spent about two straight seconds backed up. The worst frame
    /// stays taped as `cliW` beside the mean's `cli`.
    private func evaluatePerformanceWarning() {
        perfSampleCount += 1

        let frameInterval = 1000.0 / Double(max(settings.fps, 1))
        let clientSlow = statistics.clientMilliseconds > 2 * frameInterval
        let hostSlow = statistics.hostMilliseconds > 15
        // With asynchronous decompression this call returns once the frame is
        // queued, so it is a handoff and normally microseconds. Whole frame
        // intervals spent here is VideoToolbox refusing to take work, which is
        // this Mac starved rather than a picture that is expensive to decode.
        // One measured session peaked at 484 ms against a 4.2 ms frame interval
        // while the host held 4.4 ms. See ``decodeMilliseconds``.
        let handoffSlow = statistics.decodeMilliseconds > 2 * frameInterval
        // Advanced Profiling only, so this reads zero and contributes nothing
        // with profiling off. When it is on it catches the case the frame
        // timings miss: the runloop blocked while frames still flowed, which is
        // what a saturated `WindowServer` does to input before it touches video.
        let mainThreadStalled = statistics.mainThreadStallMilliseconds > 50
        let macSaturated = clientSlow || handoffSlow || mainThreadStalled

        // Both trackers below run on every sample, the skipped first one
        // included. A stream's first second is its worst: window creation, the
        // fullscreen transition, the display-mode change and the keyframe ramp
        // all land there, and they stall the input path hard enough to batch
        // motion into the seconds that follow. Recording that is the whole
        // point. Reading it as a clean bout instead would fire the polling
        // advisory on every launch.
        let uptime = ProcessInfo.processInfo.systemUptime
        if macSaturated { lastSaturatedAt = uptime }

        // The delay-batching bout detector, tuned to fire only when the
        // batching is really bad (the first cut at 5 stale events and 2
        // bout-seconds tripped on streams that felt fine). The arithmetic
        // behind 16: at the default coalescing cadence of ~240 events/s, one
        // ~33 ms held slice carries about 8 events, so 16 stale events in one
        // second means at least two full slices, motion arriving in visible
        // lumps rather than one stray straggler (the taped bouts ran ~100 ms;
        // moonlight-qt#1224 documents the same collapse).
        let boutThisSample = statistics.staleMotionDropped >= Self.staleMotionBoutEvents
        if boutThisSample {
            if warnedStalePolling, uptime - lastStaleBoutAt > 10 {
                warnedStalePolling = false
                stalePollingBoutSeconds = 0
            }
            lastStaleBoutAt = uptime
            stalePollingBoutSeconds += 1
        }

        // The first sample covers a partial second and the ramp from the
        // first keyframe; the recorder drops it, and so does this. Its numbers
        // still fed the two trackers above.
        guard perfSampleCount > 1 else { return }

        hostStrikes = hostSlow ? hostStrikes + 1 : 0
        networkStrikes = hostReportsPoorConnection ? networkStrikes + 1 : 0
        saturationStrikes = macSaturated ? saturationStrikes + 1 : 0

        // Never over a status toast. The sampler only runs while streaming
        // and the status toast only shows when not, but the guard costs one
        // comparison and outlives any refactor of either fact.
        guard phase.isStreaming else { return }

        let now = ContinuousClock.now
        let canShowPerformanceToast = lastPerformanceToast.map {
            now - $0 >= .seconds(20)
        } ?? true
        guard canShowPerformanceToast else { return }

        // Saturation speaks first. When this Mac is the bottleneck every other
        // condition here is downstream of it, and naming the mouse or the
        // bitrate while the machine is pinned sends the user to fix the wrong
        // thing. Two consecutive samples, the same debounce as the rest.
        if saturationStrikes >= 2 {
            let detail: String
            if handoffSlow {
                detail = String(format: "VideoToolbox took %.0f ms to accept a frame",
                                statistics.decodeMilliseconds)
            } else if mainThreadStalled {
                detail = String(format: "the main thread stalled %.0f ms",
                                statistics.mainThreadStallMilliseconds)
            } else {
                detail = String(format: "frames waited %.0f ms here, %.0f ms on %@",
                                statistics.clientMilliseconds,
                                statistics.hostMilliseconds, host.name)
            }
            let text = "This Mac can't keep up: \(detail). Quit what else is running."
            lastPerformanceToast = now
            ServalLog.event(.macSaturated, text)
            showToast(.performance, text, for: Self.performanceToastDuration)
            return
        }

        // Once per bout, and only for a bout this Mac was otherwise healthy
        // through. Nothing on either end fixes a mouse that outruns the input
        // path; the mouse's own polling-rate setting does, so the user gets
        // told once and not nagged.
        //
        // Three things have to be true beyond a bout existing. It has to be
        // happening in the sample at hand: `stalePollingBoutSeconds` never
        // decays, so testing it for anything above zero would arm the advisory
        // for the rest of the session and fire it at the first clean second
        // that came along. The look-back is because a stall does not batch the
        // events inside its own second and no others: the input path hands over
        // what it held once it is running again, so the late stamps land in the
        // second *after* the stall and a same-second test misses the cause by
        // one sample. The settle window is because every stream's opening
        // seconds batch motion no matter what mouse is plugged in, so the mouse
        // cannot be named until the stream has run long enough for that to mean
        // something.
        let followsSaturation = uptime - lastSaturatedAt <= Self.saturationMemorySeconds
        if !warnedStalePolling, boutThisSample,
           !followsSaturation, perfSampleCount > Self.mousePollingSettleSamples {
            warnedStalePolling = true
            let advisory = "Motion is arriving in batches while everything else keeps up. If this mouse polls above 1000 Hz, turn it down."
            lastPerformanceToast = now
            ServalLog.event(.mousePollingRate, advisory)
            showToast(.performance, advisory, for: Self.performanceToastDuration)
            return
        }

        // Two consecutive samples before any condition speaks, mirroring
        // moonlight-qt's two-window rule. What is left is the far end: the
        // host's encoder and the link.
        let text: String
        if hostStrikes >= 2 {
            text = String(format: "%@ is taking %.0f ms to encode each frame.",
                          host.name, statistics.hostMilliseconds)
        } else if networkStrikes >= 2 {
            // moonlight-qt gates its lower-bitrate suggestion at 5000 kbps;
            // same threshold here.
            text = settings.bitrateKbps > 5000
                ? "Losing frames on the network. Try a lower bitrate."
                : "Losing frames on the network."
        } else {
            return
        }
        lastPerformanceToast = now
        ServalLog.event(.performanceWarning, text)
        showToast(.performance, text, for: Self.performanceToastDuration)
    }

    /// One route reading at stream start, and no monitor left running.
    ///
    /// Two questions come out of the same `NWPath`: whether to hand AWDL to
    /// this stream, and whether to say out loud that an ethernet cable is
    /// plugged in and sitting idle. They used to take a monitor, a queue and a
    /// two-second deadline each for one answer. The radio comes first because
    /// it changes how the stream runs; the toast is only a remark.
    private func checkStreamRoute() {
        routeCheckTask?.cancel()
        routeCheckTask = Task { [weak self] in
            guard let self else { return }
            let route: StreamRouteCheck.Route
            if let sampled = initialRoute {
                initialRoute = nil
                route = sampled
            } else {
                route = await StreamRouteCheck.currentRoute()
            }
            guard !Task.isCancelled else { return }
            warnIfFastLaneDisabled(route)
            await suppressAWDL(for: route)
            await warnIfWifiBesideEthernet(route)
        }
    }

    /// Hands AWDL to a Wi-Fi stream as it starts connecting, not once it is up.
    ///
    /// The request used to wait for `.streaming`, so the handshake and the
    /// first seconds of every Wi-Fi stream still shared the radio, and FastLane
    /// visibly came on a moment after the picture did. The route answers in
    /// milliseconds, or is already known from the launch sample, so there is
    /// nothing to wait for. The route check at `.streaming` still asks too, and
    /// its request costs nothing once this one is confirmed.
    ///
    /// Teardown cancels this task before it restores AWDL. The checks and the
    /// call have no suspension between them, and teardown runs on the main
    /// actor, so either teardown sees the suppress in flight and waits for it,
    /// or this sees the cancellation and never makes the call.
    private func suppressAWDLWhileConnecting() {
        connectingSuppressionTask?.cancel()
        connectingSuppressionTask = Task { [weak self] in
            guard let self, AWDLSuppression.isEnabled else { return }
            let route: StreamRouteCheck.Route
            if let sampled = initialRoute {
                route = sampled
            } else {
                route = await StreamRouteCheck.currentRoute()
            }
            guard !Task.isCancelled, !userRequestedEnd, !phase.isEnded, route.isOnWifi else { return }
            await AWDLSuppression.shared.suppress()
        }
    }

    /// A Wi-Fi stream without the helper keeps sharing its radio with AWDL.
    /// This route check runs once at stream start, so the warning appears once
    /// per session without leaving a network monitor behind.
    private func warnIfFastLaneDisabled(_ route: StreamRouteCheck.Route) {
        guard route.isOnWifi, !AWDLSuppression.isEnabled, phase.isStreaming else { return }
        let text = "AWDL can interrupt this Wi-Fi stream. Enable WiFi FastLane under Settings > Extensions."
        ServalLog.event(.fastlaneDisabledOnWifi, text)
        showToast(.fastLaneDisabled, text, for: .seconds(6))
    }

    /// Brings AWDL down for the life of a Wi-Fi stream, through the WiFi
    /// Fastlane helper, so the video stops stuttering and the audio stops
    /// crackling. Only a Wi-Fi stream: a wired one never shared the
    /// radio, and AWDL is left up. If the helper is not installed or enabled the
    /// suppression is a silent no-op and the stream runs unchanged; the
    /// Extensions tab is where the status shows. The matching restore lives in
    /// `teardown`, so every exit path brings AWDL back.
    private func suppressAWDL(for route: StreamRouteCheck.Route) async {
        guard route.isOnWifi, phase.isStreaming else { return }
        await AWDLSuppression.shared.suppress()
    }

    /// Is the stream leaving this Mac over Wi-Fi while an ethernet link stands
    /// ready? Wi-Fi shares the air and ethernet does not, which is the whole
    /// reason a session's recorded jitter has to be read against how it was
    /// carried. The second reading is the one the default path cannot give:
    /// whether a wired route exists at all.
    private func warnIfWifiBesideEthernet(_ route: StreamRouteCheck.Route) async {
        guard route.isOnWifiOnly, await StreamRouteCheck.isWiredAvailable() else { return }
        guard !Task.isCancelled, phase.isStreaming else { return }
        let text = "Streaming over Wi-Fi. Ethernet is connected and unused."
        ServalLog.event(.wifiBesideEthernet, text)
        showToast(.wifi, text, for: .seconds(4))
    }

    /// Holding Command-W ends the stream and returns to the host browser
    /// in the same window.
    var onHoldStopStream: (() -> Void)?

    /// Hands the stream's window to the input controller and starts guarding
    /// it, which is what keeps Escape out of AppKit's hands and stops stray
    /// keys reaching a responder that does not exist. Called as soon as the
    /// window exists, before anything is captured.
    func attach(window: NSWindow, provider: @escaping () -> NSWindow?) {
        // Presentation outlives live input when an ended stream keeps its last
        // frame and status toast on screen.
        presentationWindow = window
        // Everything AppKit offers for fullscreen lands on the window, and the
        // window hands it straight back here. The browser sets neither, so its
        // green button stays the ordinary zoom.
        (window as? StreamPresentationWindow)?.customFullscreenToggle = {
            [weak self] in self?.toggleFullscreen()
        }
        if !isTrackingFullscreenCapability {
            isTrackingFullscreenCapability = true
            trackFullscreenCapability()
        }
        updateFullscreenCapability()
        // Nothing is guarded once the session is over.
        //
        // Guarding ends in `teardown()`, but `.ended` is set *after* teardown
        // and this view is still mounted at that point, showing the ended card.
        // That state change re-renders the window configurator, whose update is
        // deferred by a main-queue hop, so the deferred call landed here after
        // the monitor had been taken away and put it straight back with no
        // stream behind it. Nothing ever removed it again: the browser returned
        // in the same window with Escape still being swallowed, and a
        // fullscreen window that Escape cannot leave is what that looks like
        // from the outside. Whether the main queue got a turn in that gap is
        // why it happened on some exits and not others.
        guard !phase.isEnded else { return }
        // The provider is refreshed every time, cheaply, so a window swap
        // cannot leave a stale reference behind.
        input.windowProvider = provider
        input.cursorCaptureViewportProvider = { [weak window] in
            guard let window, let content = window.contentView else { return nil }
            // The layer surface ignores the safe area and draws behind the
            // transparent title bar. `contentLayoutRect` cuts that strip off,
            // shrinking and shifting every normalized Y coordinate.
            return window.convertToScreen(content.convert(content.bounds, to: nil))
        }
        // The same strip the viewport deliberately keeps: the picture runs
        // behind a transparent title bar, so the top of the video and the
        // window's drag surface are the same pixels. Clicks there already
        // belong to the title bar; this is what stops hover from taking the
        // pointer on the way to it. Fullscreen has no title bar and no window
        // to drag, so it has no band.
        input.cursorCaptureTitleBarBandProvider = { [weak window] in
            guard let window, let content = window.contentView,
                  window.styleMask.contains(.titled),
                  !window.styleMask.contains(.fullScreen),
                  !StreamFullscreenMode.isActive(window) else { return nil }
            let surface = window.convertToScreen(
                content.convert(content.bounds, to: nil))
            // Only the height is taken from `contentLayoutRect`, which is the
            // one thing it reports the same way in every coordinate space.
            let height = surface.height - window.contentLayoutRect.height
            guard height > 0.5, height < surface.height else { return nil }
            return CGRect(x: surface.minX, y: surface.maxY - height,
                          width: surface.width, height: height)
        }
        input.cursorEdgeHandoffAllowed = { [weak window] edge, point in
            guard let window else { return false }
            return StreamFullscreenMode.cursorCanLeave(
                window, through: edge, at: point)
        }
        guard input.window !== window else { return }
        input.window = window
        input.beginGuarding()
        input.onHeldAction = { [weak self] action, keyCode in
            self?.held(action, keyCode: keyCode)
        }
        input.onFullscreenToggle = { [weak self] in
            self?.toggleFullscreen()
        }
        input.onStatsOverlayToggle = {
            StreamPreferences.shared.showStatistics.toggle()
        }
        input.onMicrophoneToggle = { [weak self] in
            let enabled = !StreamPreferences.shared.caracalMic
            StreamPreferences.shared.caracalMic = enabled
            self?.setMicrophoneEnabled(enabled)
        }
        // Names the mode now in force rather than whether an override is on.
        // The chord goes to whichever mode is not configured, so "on" and "off"
        // mean different pointers depending on the setup, and the only useful
        // thing to say is which one the user has right now.
        input.onPointerModeOverrideChange = { [weak self] mode in
            self?.showToast(.pointerOverride,
                            mode == .absolute ? "Absolute cursor" : "Relative cursor",
                            for: .milliseconds(1600))
        }
        input.isStreamingProvider = { [weak self] in self?.phase.isStreaming ?? false }

        // A window that cannot be dragged or resized looks the same to the user
        // whether it is fullscreen, missing the resizable style, or pinned by
        // its content, so the state goes in the log where it can be read.
        let mask = window.styleMask
        let state = "window attached:"
            + " fullscreen=\(mask.contains(.fullScreen))"
            + " resizable=\(mask.contains(.resizable))"
            + " titled=\(mask.contains(.titled))"
            + " movable=\(window.isMovable)"
            + " frame=\(NSStringFromRect(window.frame))"
            + " minSize=\(NSStringFromSize(window.contentMinSize))"
            + " aspect=\(NSStringFromSize(window.contentAspectRatio))"
        if StreamPreferences.shared.advancedProfiling {
            ServalLog.event(.sessionState, state)
        }

        // Cheap insurance: a stream window is always meant to be movable and
        // resizable, and neither is worth losing to a style mask set elsewhere.
        // Never while fullscreen, though: mutating a fullscreen window's style
        // mask drops it out of fullscreen.
        if !window.styleMask.contains(.fullScreen),
           !StreamFullscreenMode.isActive(window) {
            window.styleMask.insert(.resizable)
            window.isMovable = true
        }

        // Command-Q and Command-W are menu key equivalents, which AppKit
        // matches before any local event monitor runs, so the monitor's veto
        // never applied to them. These are the two places that can actually
        // say no.
        AppDelegate.deferQuit = { [weak self] in
            guard let self, phase.isStreaming else { return false }
            // Chromium's rule, from `-[AppController confirmQuitIfNeeded]`: the
            // hold belongs to the keystroke. A Quit picked with the mouse from
            // the app or Dock menu has no key to hold, so it stops the stream
            // and goes, rather than raising a prompt nothing can ever satisfy.
            // The old code raised one anyway and left it on screen for good.
            guard let event = NSApp.currentEvent, event.type == .keyDown else {
                quitAfterStopping()
                return true
            }
            input.beginHeldActionFromMenu(.quitApp, macKeyCode: event.keyCode)
            return true
        }
        if !(window.delegate is WindowCloseGuard) {
            let closeGuard = WindowCloseGuard(
                next: window.delegate,
                shouldBlock: { [weak self] in self?.phase.isStreaming ?? false },
                onBlocked: { [weak self] in
                    self?.input.beginHeldActionFromMenu(.stopStream, macKeyCode: 0x0D)
                },
                // The red button is Stop Streaming: the session ends, the host
                // is told to close the session, and the browser comes back in this
                // window. Nothing quits, and nothing is torn down before the
                // host has been asked.
                onCloseButton: { [weak self] in self?.onHoldStopStream?() },
                // AppKit's standard green button remains intact. Its delegate
                // zoom request is redirected to the same custom fullscreen
                // path used by Globe-F and the Stream menu.
                onZoomButton: { [weak self] in self?.toggleFullscreen() })
            windowCloseGuard = closeGuard
            guardedWindow = window
            window.delegate = closeGuard
        }
    }

    /// Installed by `WindowConfigurator` so `AppModel.endStream` can release
    /// fullscreen, aspect lock, and stream chrome at the start of the exit
    /// dissolve rather than 360 ms later in `dismantleNSView`.
    @ObservationIgnored var onRelinquishWindow: (() -> Void)?

    /// Hands the shared window back to the host browser immediately.
    func relinquishWindowToBrowser() {
        let relinquish = onRelinquishWindow
        onRelinquishWindow = nil
        relinquish?()
    }

    /// The other half of ``attach(window:provider:)``: the stream view has left
    /// its window, so nothing here guards it any more.
    ///
    /// Guarding used to end only in `teardown()`, which is a different event.
    /// A session ends while its view is still on screen; the view goes away
    /// later, when the browser comes back. Tying the monitor's removal to the
    /// view means it cannot outlive the stream window whatever order the
    /// teardown and the last SwiftUI update happen to run in.
    func detachWindow() {
        onRelinquishWindow = nil
        if let windowCloseGuard, let guardedWindow {
            windowCloseGuard.restoreDelegate(on: guardedWindow)
        }
        // The browser is about to have this window back, with no fullscreen of
        // any kind: no target for AppKit's command, and no capability to offer
        // it with.
        if let window = presentationWindow as? StreamPresentationWindow {
            window.customFullscreenToggle = nil
            window.collectionBehavior.remove(.fullScreenPrimary)
            window.collectionBehavior.remove(.fullScreenAuxiliary)
            window.collectionBehavior.insert(.fullScreenNone)
        }
        windowCloseGuard = nil
        guardedWindow = nil
        presentationWindow = nil
        input.endGuarding()
        endBackgroundCaptureActivity()
    }

    /// Command-U. Deliberately one chord until a real binding model
    /// replaces it.
    func releasePointer() {
        input.stopCapture()
    }

    /// Applies the Controls toggle to the live capture without changing its
    /// configured relative/absolute input mode.
    func setCaracalCursorEnabled(_ enabled: Bool) {
        isCursorHandoffEnabled = enabled
        input.setCursorSyncEnabled(enabled)
    }

    /// Applies the Quick settings microphone toggle to the running stream.
    ///
    /// Live, unlike the clipboard and colour toggles. Turning a microphone off
    /// is expected to stop it now rather than at the start of the next stream.
    func setMicrophoneEnabled(_ enabled: Bool) {
        guard phase.isStreaming else { return }
        if enabled {
            startMicrophone()
        } else {
            stopMicrophone()
        }
        showToast(.microphone,
                  enabled ? "Caracal Chat on" : "Caracal Chat muted",
                  for: .seconds(1.8))
    }

    /// Turns on the Xbox 360 voice effect for outgoing microphone audio.
    func setXboxThreeSixtyVoiceEnabled(_ enabled: Bool) {
        microphone.setEffectEnabled(enabled)
    }

    /// Whether the microphone is actually capturing right now, which is what
    /// the hidden menu item keys off rather than the stored preference.
    var isMicrophoneRunning: Bool { microphone.isRunning }

    /// Cancels any pending start and stops capture on the serial microphone
    /// queue so teardown never waits on an in-flight Core Audio open.
    private func stopMicrophone() {
        microphoneWanted = false
        _ = microphoneGeneration.advance()
        microphoneTask?.cancel()
        microphoneTask = nil
        let microphone = self.microphone
        microphoneQueue.async {
            microphone.stop()
        }
    }

    /// Asks for the microphone grant if it has not been asked for, then starts.
    ///
    /// Split into its own method because the permission request is async and
    /// the two callers, connect and the live toggle, both need it. The stream
    /// never waits on any of this.
    private func startMicrophone() {
        guard !microphoneWanted else { return }
        microphoneWanted = true
        let mine = microphoneGeneration.advance()
        microphoneTask?.cancel()
        let sessionAtRequest = session

        // Logged before the request, not after. `requestAccess` blocks until a
        // person answers the prompt, and a prompt that never appears blocks it
        // forever. Re-signing the app on every debug build can reset its TCC
        // identity, so this is a real state and not a hypothetical one: without
        // a line here it looks exactly like the microphone was never asked for.
        // Diagnostic detail, not a lifecycle event: what the permission was and
        // which guard abandoned a start. Advanced Profiling only, the same as
        // the signal levels it sits beside. A real failure still logs AUD-008
        // whatever this says.
        let detailed = StreamPreferences.shared.advancedProfiling
        let access = MicrophoneAccess.current()
        // Always when macOS is about to ask: the request can wait forever on
        // a prompt that never shows, and that should not need profiling to see.
        if detailed || access == .undetermined {
            ServalLog.event(.microphoneAccess, "Microphone permission is \(access). Starting the mic.")
        }

        microphoneTask = Task { @MainActor [weak self] in
            let granted = await MicrophoneAccess.request()
            guard let self else { return }
            guard !Task.isCancelled, self.microphoneGeneration.matches(mine) else { return }

            guard granted == .allowed else {
                self.microphoneWanted = false
                self.microphoneTask = nil
                ServalLog.failure(.microphoneUnavailable, """
                    macOS is not allowing Serval the microphone, so nothing is being sent \
                    to the host. Grant it in System Settings, Privacy & Security, Microphone.
                    """)
                return
            }
            // The grant can take arbitrarily long: the prompt waits for a
            // person. Everything about this stream may have changed by the
            // time it returns, so re-check rather than trusting what was true
            // when the request went out. Each of these used to return in
            // silence, which is how a stream could stream for a minute with no
            // microphone and no explanation anywhere.
            guard self.session === sessionAtRequest else {
                self.microphoneWanted = false
                self.microphoneTask = nil
                if detailed {
                    ServalLog.event(.microphoneAccess, "The stream ended while the microphone prompt was up.")
                }
                return
            }
            guard self.phase.isStreaming else {
                self.microphoneWanted = false
                self.microphoneTask = nil
                if detailed {
                    ServalLog.event(.microphoneAccess,
                                    "The stream is no longer running (\(self.phase)), so the microphone was not started.")
                }
                return
            }
            guard StreamPreferences.shared.caracalMic else {
                self.microphoneWanted = false
                self.microphoneTask = nil
                if detailed {
                    ServalLog.event(.microphoneAccess, "Caracal Chat was switched off before the microphone opened.")
                }
                return
            }

            let preferredUID = StreamPreferences.shared.micDeviceUID
            let effectEnabled = StreamPreferences.shared.xboxThreeSixtyVoice
            let measuresSignal = StreamPreferences.shared.advancedProfiling
            let microphone = self.microphone
            let sink = self.session
            let queue = self.microphoneQueue
            let generation = self.microphoneGeneration

            let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                queue.async {
                    guard generation.matches(mine) else {
                        continuation.resume(returning: false)
                        return
                    }
                    microphone.setEffectEnabled(effectEnabled)
                    let ok = microphone.start(preferredUID: preferredUID,
                                              sink: sink,
                                              measuresSignal: measuresSignal)
                    continuation.resume(returning: ok)
                }
            }

            guard self.microphoneGeneration.matches(mine) else { return }
            self.microphoneTask = nil
            if !started {
                self.microphoneWanted = false
            }
        }
    }

    /// Puts this stream's window into or out of edge-to-edge custom fullscreen.
    /// App Intents target the stream window rather than whichever window happens
    /// to be key.
    func setFullscreen(_ on: Bool) {
        guard let window = presentationWindow else { return }
        if on {
            guard canEnterFullscreen else { return }
            _ = enterFullscreen(window: window, targetScreen: nil)
        } else if StreamFullscreenMode.exit(
            window,
            updatePresentationState: { [weak self] in
                self?.isFullscreen = false
            }
        ) {
            input.stopCapture()
        }
    }

    func toggleFullscreen() {
        guard let window = presentationWindow else { return }
        let actual = StreamFullscreenMode.isActive(window)
            || window.styleMask.contains(.fullScreen)
        setFullscreen(!actual)
    }

    /// With an entrance, the pointer is captured once the window has filled
    /// the display rather than while it is still growing under it.
    @discardableResult
    func enterFullscreen(window: NSWindow, targetScreen: NSScreen?,
                         entrance: StreamFullscreenMode.Entrance? = nil) -> Bool {
        guard canEnterFullscreen else { return false }
        let entrance = entrance.map { entrance in
            StreamFullscreenMode.Entrance(restoringFrame: entrance.restoringFrame) { [weak self] filled in
                entrance.completion(filled)
                guard filled, let self, !self.input.isCapturing else { return }
                self.captureAfterTransition()
            }
        }
        let entered = StreamFullscreenMode.enter(
            window,
            targetScreen: targetScreen,
            entrance: entrance,
            updatePresentationState: { [weak self] in
                self?.isFullscreen = true
            })
        guard entered else { return false }
        if entrance == nil, !input.isCapturing {
            captureAfterTransition()
        }
        return true
    }

    // MARK: - Keeping the display awake

    /// Input sent through a stream does not count as local activity, so
    /// without an assertion the display sleeps mid-session.
    private func holdDisplayAwake() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
            reason: "Streaming Desktop")
    }

    private func releaseDisplay() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        activity = nil
    }

    /// macOS reduces timer and I/O precision for an inactive application. A
    /// background hover capture is direct user interaction, so keep streaming
    /// work at the interactive tier until that pointer is released.
    private func beginBackgroundCaptureActivity() {
        guard backgroundCaptureActivity == nil else { return }
        backgroundCaptureActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInteractive,
            reason: "Interacting with a background stream")
    }

    private func endBackgroundCaptureActivity() {
        if let backgroundCaptureActivity {
            ProcessInfo.processInfo.endActivity(backgroundCaptureActivity)
        }
        backgroundCaptureActivity = nil
    }

    /// The lid closing or the machine sleeping ends the session cleanly rather
    /// than leaving a half-dead connection to time out.
    private func watchForSleep() {
        guard sleepObserver == nil else { return }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task {
                    // The ending is decided here, before teardown files the
                    // summary record; the phase still changes only after
                    // teardown, as it always has on this path.
                    let ending = StreamEnding(
                        title: "The stream stopped when this Mac slept",
                        message: "The desktop session may still be active on \(self.host.name).",
                        canReconnect: true,
                        code: DiagnosticCode.sessionEnd.rawValue)
                    self.attemptEnding = ending
                    await self.teardown()
                    ServalLog.event(.sessionEnd,
                                  "The stream stopped when this Mac slept; the desktop session may still be active on \(self.host.name)")
                    self.phase = .ended(ending)
                }
            }
        }
    }

    // MARK: - Statistics

    /// Samples once a second while streaming, whether or not the overlay is
    /// shown, so every session leaves numbers behind. Reading a few counters
    /// once a second does not register against a 240 fps stream.
    ///
    /// Opens this attempt's session log before the first request goes out.
    ///
    /// It used to open at `.streaming`, in ``startSamplingStatistics()``. That
    /// meant the whole connect sequence had no session log to land in: RTSP,
    /// the core attach, and every way a start can fail all fell back to the app
    /// log. A failed connect is when a session log is worth the most, and it was
    /// the one case that never had one.
    ///
    /// One file per attempt, so a reconnect gets its own and the two can be read
    /// apart.
    private func openSessionLog(resuming: Bool, keyRecoveredFromDisk: Bool) {
        diagnostics?.close()
        // One durable summary record per attempt, opened here for the same
        // reason the session log is: a connect that fails before streaming is
        // when the record is worth the most.
        attemptStartedAt = Date()
        attemptEnding = nil
        let profiling = StreamPreferences.shared.advancedProfiling
        // What Advanced Profiling adds to the log, decided per attempt.
        ServalCoreLog.setVerbose(profiling)
        input.logsProfilingEvents = profiling
        StreamFullscreenMode.logsOrderingChanges = profiling
        diagnostics = StreamDiagnostics(hostName: host.name,
                                        settings: settings,
                                        scope: String(describing: networkScope),
                                        profiling: profiling)
        // "key recovered from disk" marks a resume no living controller asked
        // for: the key came from `SessionKeyStore`, so the launch before this
        // one died without ending its session.
        ServalLog.event(.sessionStarting,
                        "\(resuming ? "resuming" : "starting") Desktop on \(host.name), "
                        + "\(settings.width)x\(settings.height)@\(settings.fps) at "
                        + "\(settings.bitrateKbps / 1000) Mbps, \(networkScope)"
                        + ", display=\(display.logName)"
                        + (keyRecoveredFromDisk ? ", key recovered from disk" : "")
                        + (profiling ? ", profiling on" : ""))
    }

    private func startSamplingStatistics() {
        streamingSince = .now
        // The first sample's deltas start here. `lastSampleTime` otherwise
        // still holds the controller's construction or the previous stream's
        // last sample, so the first second divided one second of frames by the
        // whole connect, or by the gap between streams, and under-reported fps.
        // The renderer's counters run across reconnects, so the frame
        // baselines have to be read now too.
        let counters = video.statistics
        lastFrameCount = counters.framesDecoded
        lastSubmittedCount = counters.framesSubmitted
        lastSampleTime = .now
        let counts = ServalCoreLog.recoveryCounters
        lastRecoveryCounts = [counts.unrecoverableFrames, counts.frameInvalidations, counts.keyframeRequests]
        lossEpisode = nil
        let profiling = StreamPreferences.shared.advancedProfiling
        input.cursorSync.detailedDiagnostics = profiling
        // The `nsDY`/`gcDY` sign check on the tape. Off otherwise, so the
        // GameController handler is not adding to an atomic a thousand times a
        // second for a number nobody is going to read.
        input.recordsDeltaSignSums = profiling
        // The only measurement of the path that actually carries motion. Same
        // bar as the sign sums: off, each handler pays one relaxed load.
        input.recordsMotionTiming = profiling
        // Checked once the window has a screen. `setPresentationDisplay` covers
        // every later move between displays, but a stream that starts on the
        // fast panel never fires that and would otherwise say nothing. Cleared
        // first so a reconnect onto the same pair of displays warns again.
        lastMouseGatingState = nil
        checkMouseInputGating()
        ServalLog.event(.sessionStart,
                      "Desktop on \(host.name), \(settings.width)x\(settings.height)@\(settings.fps) at \(settings.bitrateKbps / 1000) Mbps, "
                      + "connected \(Self.milliseconds(since: requestStarted)) ms after the request"
                      + (profiling ? ", profiling on" : ""))
        // The colour instruments and CVDisplayLink timing are Advanced
        // Profiling only. Ordinary per-frame counters run either way, so a
        // non-profiling stream still reports how many frames resolved PQ
        // against SDR.
        video.setAdvancedProfilingEnabled(profiling)
        if profiling {
            displayColorProbe.start(
                headroom: { [weak self] in
                    Double((self?.input.window?.screen ?? NSScreen.main)?
                        .maximumExtendedDynamicRangeColorComponentValue ?? 1)
                },
                layerIsHigh: { [weak self] in self?.video.layerIsExtendedRange ?? false },
                layerExpected: { [weak self] in self?.video.layerExpectedExtendedRange ?? false })
        }
        // A reconnect is a new stream: its warnings start from a clean slate,
        // with the startup suppression and debounce counting from zero again.
        perfSampleCount = 0
        saturationStrikes = 0
        hostStrikes = 0
        networkStrikes = 0
        hostReportsPoorConnection = false
        lastPerformanceToast = nil
        stalePollingBoutSeconds = 0
        warnedStalePolling = false
        lastStaleBoutAt = 0
        lastSaturatedAt = 0
        statisticsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                // A cancelled sleep returns at once, and `phase` can still read
                // `.streaming` while a sleep teardown runs, so cancellation is
                // tested here and not only by the loop condition.
                guard !Task.isCancelled, let self, phase.isStreaming else { return }
                sampleStatistics()
            }
        }
    }

    /// Refreshes the overlay's fast-moving numbers at 8 Hz while the overlay
    /// is on screen, from the renderer's instant read path, which never
    /// touches the 1 Hz measurement window: the recorder's numbers stay
    /// comparable from one session to the next. 8 Hz because the
    /// worst-in-flight and worst-client maxima are spike indicators: a
    /// backlog that lives for 120 ms shows on the next read here, where the
    /// 1 Hz sample catches it one time in eight. Runs only while the overlay
    /// is visible; with the HUD off this task does not exist.
    func beginOverlayRefresh() {
        guard overlayTask == nil else { return }
        overlayTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(125))
                guard !Task.isCancelled, let self, phase.isStreaming else { return }
                refreshOverlayStatistics()
            }
        }
    }

    /// Stops the fast refresh when the overlay leaves the screen. The 1 Hz
    /// sampler keeps running for the recorder; only the visual refresh stops.
    func endOverlayRefresh() {
        overlayTask?.cancel()
        overlayTask = nil
    }

    /// The between-samples update. Instantaneous values are replaced; the
    /// windowed maxima and the drop count are only ever raised, and the next
    /// 1 Hz sample resets them when its window closes. A spike therefore
    /// shows within 125 ms and stays up for one to two seconds, instead of
    /// flashing for whatever fraction of its window remained.
    private func refreshOverlayStatistics() {
        let instant = video.instant
        var fast = statistics
        fast.queueDepth = max(StreamSession.pendingVideoFrames(), instant.inFlightFrames)
        fast.clientMilliseconds = Double(instant.lastFrameAge.components.attoseconds) / 1e15
        fast.worstQueueDepth = max(fast.worstQueueDepth, instant.worstInFlightFrames)
        fast.worstClientMilliseconds = max(fast.worstClientMilliseconds,
                                           instant.worstClientMilliseconds)
        fast.droppedFrames = max(fast.droppedFrames, instant.framesDroppedInWindow)
        statistics = fast
    }

    /// Writes what this session measured, once, at the end, to both files, and
    /// returns the line so the durable attempt record can carry it.
    ///
    /// `SES-003` is the one session code at app scope, so the summary outlives
    /// the session log that would otherwise be rotated away. The readouts
    /// (`serval://diagnostics?kind=summary` and the diagnostics intent) no
    /// longer grep it out of the app log — they read the attempt record, which
    /// also survives a relaunch and covers attempts this guard skips — but the
    /// line stays where a person reading the log expects the numbers to be.
    /// The second copy keeps the session file self-contained.
    ///
    /// The app log rather than the unified log, because `log show` can stop
    /// returning old entries and take every session's numbers with it. The app
    /// log has no logd between the measurement and the reader.
    @discardableResult
    private func logSessionSummary() -> String? {
        guard let diagnostics, diagnostics.sampleCount > 1, let started = streamingSince else { return nil }
        streamingSince = nil
        let line = diagnostics.summary(host: host.name,
                                       settings: settings,
                                       scope: networkScope,
                                       bitrateScope: bitrateScope,
                                       bitrateIsAutomatic: bitrateIsAutomatic,
                                       duration: .now - started)
        ServalLog.event(.sessionSummary, line)
        diagnostics.logStreamEvent("[\(DiagnosticCode.sessionSummary.rawValue)] " + line)
        return line
    }

    /// Files the durable record of this attempt: outcome, ending, and the
    /// stats line when there is one. Synchronous on purpose — a Shortcut that
    /// stops a stream and reads the summary in its next step must find the
    /// record on disk by the time the stop returns, and the async log queue
    /// gave that read the previous session's answer.
    private func recordAttemptSummary(streamed: Duration, statsLine: String?) {
        guard let startedAt = attemptStartedAt else { return }
        attemptStartedAt = nil
        let seconds = Double(streamed.components.seconds)
            + Double(streamed.components.attoseconds) / 1e18
        summaryStore.save(SessionSummary(
            outcome: attemptEnding?.isFailure == true ? .failed : .completed,
            hostName: host.name,
            startedAt: startedAt,
            endedAt: Date(),
            streamedSeconds: seconds,
            endingCode: attemptEnding?.code,
            endingTitle: attemptEnding?.title,
            endingMessage: attemptEnding?.message,
            statsLine: statsLine))
    }

    /// One `NET-011` line per burst of video loss, from counters the core-log
    /// bridge keeps whatever the log level. A burst ends after two seconds
    /// with no new loss.
    private func trackLossEpisode() {
        let counts = ServalCoreLog.recoveryCounters
        let now = [counts.unrecoverableFrames, counts.frameInvalidations, counts.keyframeRequests]
        defer { lastRecoveryCounts = now }
        guard var episode = lossEpisode else {
            if now != lastRecoveryCounts {
                lossEpisode = LossEpisode(start: .now, base: lastRecoveryCounts,
                                          last: now, lastMoved: .now)
            }
            return
        }
        if now != episode.last {
            episode.last = now
            episode.lastMoved = .now
            episode.quietSamples = 0
            lossEpisode = episode
            return
        }
        episode.quietSamples += 1
        guard episode.quietSamples >= 2 else {
            lossEpisode = episode
            return
        }
        let span = episode.start.duration(to: episode.lastMoved).components.seconds + 1
        ServalLog.event(.videoLossRecovered,
                        "video loss recovered after about \(span) s: "
                        + "\(now[0] - episode.base[0]) unrecoverable frame(s), "
                        + "\(now[1] - episode.base[1]) reference invalidation(s), "
                        + "\(now[2] - episode.base[2]) keyframe request(s)")
        lossEpisode = nil
    }

    private func sampleStatistics() {
        let video = self.video.statistics
        // Each sample describes the last second, not the whole session.
        self.video.beginStatisticsWindow()
        // Both taken here and nowhere else, so their windows line up with the
        // rest of the sample rather than fragmenting.
        let probe = displayColorProbe.take()
        let colorSample = self.video.takeColorSample()
        logColorEvents(colorSample)
        trackLossEpisode()
        let now = ContinuousClock.now
        let elapsed = Double((now - lastSampleTime).components.seconds)
            + Double((now - lastSampleTime).components.attoseconds) / 1e18
        let frames = video.framesDecoded - lastFrameCount
        let submitted = video.framesSubmitted - lastSubmittedCount
        lastFrameCount = video.framesDecoded
        lastSubmittedCount = video.framesSubmitted
        lastSampleTime = now

        // Audio's window, taken here and nowhere else so it lines up with the
        // video window rather than fragmenting against it.
        let audioRange = audio.takeBufferRangeMilliseconds()
        let audioWritten = audio.writtenFrames
        let audioPlayed = audio.playedFrames
        let audioUnderrunsNow = audio.bufferUnderruns
        let audioStarvationsNow = audio.bufferStarvations
        let audioTrimmedNow = audio.trimmedFrames
        let audioWrittenDelta = max(0, audioWritten - lastAudioWritten)
        let audioPlayedDelta = max(0, audioPlayed - lastAudioPlayed)
        let audioUnderrunDelta = max(0, audioUnderrunsNow - lastAudioUnderruns)
        let audioStarvationDelta = max(0, audioStarvationsNow - lastAudioStarvations)
        let audioTrimmedDelta = max(0, audioTrimmedNow - lastAudioTrimmed)
        lastAudioWritten = audioWritten
        lastAudioPlayed = audioPlayed
        lastAudioUnderruns = audioUnderrunsNow
        lastAudioStarvations = audioStarvationsNow
        lastAudioTrimmed = audioTrimmedNow

        let rtt = StreamSession.estimatedRTT()
        // Taken, not read: each sample describes its own second, the same way
        // the video window is reopened above.
        let input = self.input.takeInputAge()
        // Taken every second whether or not profiling is on, so a window is
        // never left to accumulate across two of them. With profiling off both
        // are zero, because nothing was ever added.
        let deltaSigns = self.input.takeDeltaSignSums()
        if StreamPreferences.shared.advancedProfiling {
            for trace in self.input.cursorSync.takeDetailedTrace() {
                diagnostics?.logStreamEvent("[\(DiagnosticCode.cursorTrace.rawValue)] " + trace)
            }
        }
        statistics = StreamStatistics(
            framesPerSecond: elapsed > 0 ? Int((Double(frames) / elapsed).rounded()) : 0,
            receivedFramesPerSecond: elapsed > 0 ? Int((Double(submitted) / elapsed).rounded()) : 0,
            droppedFrames: video.framesDroppedInWindow,
            decodeMilliseconds: Double(video.lastDecodeDuration.components.attoseconds) / 1e15,
            // With direct submit the core's queue is normally empty. The
            // renderer value is the larger of hardware-decode in-flight and
            // decoded frames waiting for presentation, so a hidden presenter
            // backlog appears here too.
            queueDepth: max(StreamSession.pendingVideoFrames(), self.video.inFlightFrames),
            worstQueueDepth: max(StreamSession.pendingVideoFrames(), video.worstInFlightFrames),
            clientMilliseconds: video.clientMilliseconds,
            worstClientMilliseconds: video.worstClientMilliseconds,
            cvDisplayLinkCallbacks: video.cvDisplayLinkCallbacks,
            cvDisplayPeriodMilliseconds: video.cvDisplayPeriodMilliseconds,
            cvCallbackLeadMilliseconds: video.cvCallbackLeadMilliseconds,
            cvPacedFrames: video.cvPacedFrames,
            cvPacerWaitMilliseconds: video.cvPacerWaitMilliseconds,
            cvWorstPacerWaitMilliseconds: video.cvWorstPacerWaitMilliseconds,
            cvPresentationLateMilliseconds: video.cvPresentationLateMilliseconds,
            cvLateFrames: video.cvLateFrames,
            hostMilliseconds: video.hostProcessingMilliseconds,
            worstHostMilliseconds: video.worstHostMilliseconds,
            networkMilliseconds: video.receptionMilliseconds,
            audioFramesPlayed: audio.playedFrames,
            audioBufferMilliseconds: audio.bufferMilliseconds,
            roundTripMilliseconds: rtt?.milliseconds,
            jitterMilliseconds: rtt?.variance,
            lostAudioPackets: audio.lostPackets,
            audioUnderruns: audioUnderrunsNow,
            audioOverruns: audio.droppedPackets,
            audioBufferMinMilliseconds: audioRange.minimum,
            audioBufferMaxMilliseconds: audioRange.maximum,
            audioStarvationsInWindow: audioStarvationDelta,
            audioUnderrunsInWindow: audioUnderrunDelta,
            audioFramesWrittenInWindow: audioWrittenDelta,
            audioFramesPlayedInWindow: audioPlayedDelta,
            audioFramesTrimmedInWindow: audioTrimmedDelta,
            audioBufferTargetMilliseconds: audio.bufferTargetMilliseconds,
            pointerTransports: self.input.takeTransportsSeen(),
            inputAgeMilliseconds: input.medianMilliseconds,
            worstInputAgeMilliseconds: input.worstMilliseconds,
            inputEventsPerSecond: input.eventCount,
            inputWaitingMilliseconds: input.waitingMilliseconds,
            worstInputWaitingMilliseconds: input.worstWaitingMilliseconds,
            mainThreadStallMilliseconds: diagnostics?.takeMainThreadStall() ?? 0,
            maxDeliveryGapMilliseconds: input.maxDeliveryGapMilliseconds,
            pointerCaptured: self.input.isCapturing,
            pointerRelative: self.input.activePointerMode == .relative,
            worstEventDeltaMagnitude: input.worstDeltaMagnitude,
            deltaMagnitudeTotal: input.deltaTotal,
            staleMotionDropped: self.input.takeStaleMotionDropped(),
            appKitDeltaYSum: deltaSigns.appKit,
            gameControllerDeltaYSum: deltaSigns.gameController,
            motionSource: self.input.authoritativeMotionSource == .gameController ? "g" : "a",
            motionTiming: self.input.takeMotionTiming(),
            controlSendStalls: CoreLogDiagnostics.counters.controlSendStalls,
            inputQueueWarnings: CoreLogDiagnostics.counters.inputQueueWarnings,
            hdrRequested: settings.requestsHDR,
            hdrActive: self.video.isStreamingHDR,
            // Read from the screen the stream window actually sits on, once a
            // second on the main thread, never the frame path. Live rather
            // than the negotiation-time value: headroom moves when macOS's
            // HDR toggle or brightness changes mid-session.
            edrHeadroom: Double((self.input.window?.screen ?? NSScreen.main)?
                .maximumExtendedDynamicRangeColorComponentValue ?? 1),
            edrHeadroomMin: probe.minHeadroom,
            edrHeadroomMax: probe.maxHeadroom,
            edrHeadroomChanges: probe.headroomChanges,
            layerRangeChanges: probe.layerChanges,
            layerRangeDisagreements: probe.layerDisagreements,
            color: colorSample)
        diagnostics?.record(statistics)
        rememberHeadroom()
        evaluatePerformanceWarning()
    }

    /// The brightest level the display can show right now, or nil when it
    /// can't be told. Takes 150 to 400 ms.
    private func displayPeakNits() async -> Int? {
        let screen = targetScreen
        let showsHDR = StreamPreferences.shared.resolveDisplayHDRCapability(screen)
        // Nothing above SDR white fits on a display that's in SDR, whatever it
        // reached the last time it was in HDR.
        let remembered = showsHDR ? StreamPreferences.shared.settledHeadroom(for: screen) : 1
        var headroom = remembered
        // A stream sized for another display opens there later, out of reach.
        if showsHDR, let window = presentationWindow, window.screen == screen,
           let settled = await HeadroomProbe.settledHeadroom(in: window) {
            headroom = settled
        }
        let nits = headroom.map(VideoToolboxRenderer.exactPeakNits(headroom:))
        ServalLog.event(.hdrPeak, nits.map { "display peak \($0) nits, asking the host to report it" }
            ?? "display peak not known yet, leaving the host's default")
        return nits
    }

    /// Records how bright this display gets once HDR is on it, for the next
    /// stream on a display that's slow to get there. Runs once a second.
    private func rememberHeadroom() {
        guard video.isStreamingHDR, let screen = input.window?.screen else {
            settledHeadroom.value = SettledHeadroom()
            return
        }
        if settledHeadroom.display != screen.displayID {
            settledHeadroom = (screen.displayID, SettledHeadroom())
        }
        if let headroom = settledHeadroom.value.note(
            Double(screen.maximumExtendedDynamicRangeColorComponentValue)) {
            StreamPreferences.shared.rememberSettledHeadroom(headroom, for: screen)
        }
    }

    /// Writes the second's colour-path events into the stream log, each
    /// stamped with milliseconds since the stream was set up. State changes
    /// use `HDR-T01`; decoded-luma readings use `HDR-L01`.
    ///
    /// This is the record that was missing every time an HDR defect got
    /// diagnosed from a theory: it says what the colour path actually did and
    /// when, at the resolution the defect happens at. Without Advanced
    /// Profiling, the event ring is off and this still writes nothing.
    private func logColorEvents(_ sample: ColorSample) {
        guard let diagnostics else { return }
        for event in sample.events {
            let code: DiagnosticCode = event.contains(" luma ") ? .colorLuma : .colorTransition
            diagnostics.logStreamEvent("[\(code.rawValue)] \(event)")
        }
        if sample.eventsDropped > 0 {
            diagnostics.logStreamEvent(
                "[\(DiagnosticCode.colorTransition.rawValue)] \(sample.eventsDropped) further transitions this second not recorded (ring full)")
        }
    }

    // MARK: - Teardown

    /// Runs on every exit path, and is safe to run twice.
    private func teardown() async {
        relinquishUI()
        await settle()
    }

    /// Everything the browser must not wait for and must not outlive: pointer
    /// capture, the display assertion, and the tasks that draw. All of it
    /// synchronous, so a stop hands the Mac back before it returns.
    private func relinquishUI() {
        // On every exit path, and before the next attempt: `begin` tears down
        // first, so a session that ended while the host was still quiet cannot
        // leave the reconnect showing an interruption it has not had yet.
        isInterrupted = false
        statisticsTask?.cancel()
        statisticsTask = nil
        overlayTask?.cancel()
        overlayTask = nil
        displayColorProbe.stop()
        captureTask?.cancel()
        captureTask = nil
        routeCheckTask?.cancel()
        routeCheckTask = nil
        connectingSuppressionTask?.cancel()
        connectingSuppressionTask = nil
        for task in toastTasks.values { task.cancel() }
        toastTasks.removeAll()
        toasts.removeAll()
        // Cancels the outstanding long poll and any transfer, stops sampling
        // the pasteboard, and drops the session's sequence and payloads. The
        // two operating-system clipboards are left exactly as they are: a
        // synchronized update is meant to outlive the stream that carried it.
        clipboard?.stop()
        // The microphone goes with the stream, always. There is no case where
        // it should outlive the thing it was talking to.
        stopMicrophone()
        // The offered files go with the stream. Their bytes were never fetched
        // and can only be fetched through a stream, so leaving them on offer
        // would leave files on the drive that fail the moment anybody opens
        // them.
        if let token = crateArmToken {
            CrateDrive.shared.stop(token)
            crateArmToken = nil
        }
        clipboardOverlay = nil
        input.endGuarding()
        input.cursorSyncTransportWillClose()
        endBackgroundCaptureActivity()
        releaseDisplay()
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        sleepObserver = nil
    }

    /// The rest of the teardown: none of it visible, any of it slow. Flushing
    /// this session's log is file I/O, the Wi-Fi restore is an XPC round trip,
    /// and `session.stop` joins the core's network threads before it returns.
    /// Together they are the fraction of a second that used to sit between Stop
    /// Streaming and the browser coming back. Runs after ``relinquishUI`` on
    /// every path.
    private func settle() async {
        // This attempt's log. A Reconnect can open the next one while this
        // teardown is still suspended below, and closing `diagnostics` by name
        // at the end would then close that one, and clear the active stream
        // the new attempt's core lines are routed to.
        let closing = diagnostics
        // Whatever the tape still holds belongs to this session's log, not to
        // nothing: a stream that ends mid-transition is exactly the case worth
        // reading back.
        logColorEvents(video.takeColorSample())
        // Read before logSessionSummary clears it: the record carries the
        // streamed time even when the attempt was too short for a stats line.
        let streamed = streamingSince.map { ContinuousClock.now - $0 } ?? .zero
        let statsLine = logSessionSummary()
        recordAttemptSummary(streamed: streamed, statsLine: statsLine)
        await session.stop()
        // Stop the source of connection callbacks before handing the radio
        // back. The `.connected` guard rejects a cancelled start, and this
        // second route cancellation catches work that was already executing
        // when stop began. `restore()` then waits for any suppress already on
        // the wire, so nothing can bring awdl0 down behind it.
        routeCheckTask?.cancel()
        routeCheckTask = nil
        connectingSuppressionTask?.cancel()
        connectingSuppressionTask = nil
        // A no-op unless this stream might have taken AWDL down. It runs on
        // every teardown path, including the presumptive quit, and performs
        // one fresh-connection retry if the first restore is not confirmed.
        await AWDLSuppression.shared.restore()
        eventTask?.cancel()
        eventTask = nil
        // Last, so the core's teardown and the radio restore land in this
        // stream's log rather than in serval.log. A newer attempt's
        // `openSessionLog` has already closed the log this one captured.
        if let closing, diagnostics === closing {
            closing.close()
            diagnostics = nil
        }
    }
}

import AppIntents
import AppKit
import Foundation
import MoonlightCore

// MARK: - Settings enums as intent pickers

// The App Intents metadata processor can't read AppEnum cases from an imported
// framework, so these intent enums mirror the Core settings enums (matching
// their raw values) and map back to them.

enum HDRModeChoice: String, CaseIterable, AppEnum {
    case auto, on, off
    var value: HDRMode { HDRMode(rawValue: rawValue) ?? .auto }
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "HDR"
    static let caseDisplayRepresentations: [HDRModeChoice: DisplayRepresentation] = [
        .auto: "Automatic", .on: "Always on", .off: "Off",
    ]
}

enum CodecChoice: String, CaseIterable, AppEnum {
    case automatic, h264, hevc, av1
    var value: CodecPreference { CodecPreference(rawValue: rawValue) ?? .automatic }
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Codec"
    static let caseDisplayRepresentations: [CodecChoice: DisplayRepresentation] = [
        .automatic: "Automatic", .h264: "H.264", .hevc: "HEVC", .av1: "AV1",
    ]
}

// MARK: - Streaming

struct StartStreamIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Stream"
    static let description = IntentDescription("Connect to a host's desktop.")
    static let openAppWhenRun = true

    @Parameter(title: "Host") var host: ServalHostEntity
    /// A per-launch override. Nil keeps the launch mode selected in Settings;
    /// true or false makes an automation deterministic without changing that
    /// saved setting for the stream after it.
    @Parameter(title: "Start in Fullscreen") var startInFullscreen: Bool?

    static var parameterSummary: some ParameterSummary {
        Summary("Stream \(\.$host)") {
            \.$startInFullscreen
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try await liveAppModel()
        guard model.activeStream == nil else { throw ServalIntentError.alreadyStreaming }
        let record = try hostRecord(for: host, in: model)
        model.stream(on: record, startInFullscreen: startInFullscreen)
        return .result()
    }
}

struct ReconnectIntent: AppIntent {
    static let title: LocalizedStringResource = "Reconnect Stream"
    static let description = IntentDescription("Reconnect a stream that has ended, the same as the Reconnect button on its card.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try await liveAppModel()
        guard let stream = model.activeStream else { throw ServalIntentError.noActiveStream }
        guard stream.status.actions.contains(.reconnect) else { throw ServalIntentError.cannotReconnect }
        // Returns before the connect finishes, like Start Stream.
        Task { await stream.begin() }
        return .result()
    }
}

struct StopStreamIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Stream"
    static let description = IntentDescription("End the running stream and wait for it to finish closing.")

    @Parameter(title: "Stop session on host", default: true) var stopHostSession: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try await liveAppModel()
        guard model.activeStream != nil else { throw ServalIntentError.noActiveStream }
        // Settled, not fire-and-forget: a Shortcut's next step may read the
        // session summary, and "stopped" should mean the teardown that writes
        // it has finished.
        await model.endStreamSettled(stopHostSession: stopHostSession)
        return .result()
    }
}

// MARK: - Clips

struct RecordClipIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Clip"
    static let description = IntentDescription("Save the next few seconds of the running stream's video, to play again without a host. Needs Advanced profiling.")

    @Parameter(title: "Seconds", default: 5, inclusiveRange: (1, 8)) var seconds: Int

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard (1...8).contains(seconds) else {
            throw ServalIntentError.invalidConfiguration("A clip must be 1 to 8 seconds, not \(seconds).")
        }
        let text = "Saved " + (try await liveAppModel().recordClip(seconds: seconds).summary)
        return .result(value: text, dialog: "\(text)")
    }
}

struct PlayClipIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Clip"
    static let description = IntentDescription("Play the saved clip on a loop in the stream window, without a host. Needs Advanced profiling.")
    static let openAppWhenRun = true

    @Parameter(title: "Start in Fullscreen") var startInFullscreen: Bool?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let clip = try await liveAppModel().playClip(startInFullscreen: startInFullscreen)
        let text = "Playing \(clip.summary)"
        return .result(value: text, dialog: "\(text)")
    }
}

// MARK: - Hosts

struct PairHostIntent: AppIntent {
    static let title: LocalizedStringResource = "Pair Host"
    static let description = IntentDescription("Begin pairing a host. Serval shows a PIN to type into Caracal on the host.")
    static let openAppWhenRun = true

    @Parameter(title: "Host") var host: ServalHostEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try await liveAppModel()
        let record = try hostRecord(for: host, in: model)
        // Kick off pairing and let the app's own sheet show the PIN; do not wait
        // out the handshake, which blocks until the PIN is typed on the host.
        model.startPairing(with: record)
        return .result()
    }
}

struct RemoveHostIntent: AppIntent {
    static let title: LocalizedStringResource = "Remove Host"
    static let description = IntentDescription("Forget a host.")

    @Parameter(title: "Host") var host: ServalHostEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try await liveAppModel()
        let record = try hostRecord(for: host, in: model)
        await model.remove(record)
        return .result()
    }
}

struct WakeHostIntent: AppIntent {
    static let title: LocalizedStringResource = "Wake Host"
    static let description = IntentDescription("Send Wake-on-LAN packets to a host, and say what actually went out.")

    @Parameter(title: "Host") var host: ServalHostEntity

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let model = try await liveAppModel()
        let record = try hostRecord(for: host, in: model)
        let text: String
        switch await model.wake(record) {
        case .sent(let packets):
            text = "Sent \(packets) wake packets to \(record.name)."
        case .alreadyOnline:
            // Success, not an error: a Shortcut that wakes and then streams
            // should carry on when the host turns out to be up already.
            text = "\(record.name) is already online."
        case .unavailable(let reason):
            throw ServalIntentError.wakeUnavailable(reason)
        case .sendFailed(let message):
            throw ServalIntentError.wakeSendFailed(message)
        }
        return .result(value: text, dialog: "\(text)")
    }
}

// MARK: - Settings

struct ConfigureStreamIntent: AppIntent {
    static let title: LocalizedStringResource = "Configure Stream"
    static let description = IntentDescription("""
        Change Serval's stream settings. Only the fields you set change. Stream \
        format settings apply to the next stream; Caracal Chat, Show statistics \
        and Advanced profiling apply to a running stream too. Bitrate has its \
        own Set Bitrate intent.
        """)

    @Parameter(title: "Width") var width: Int?
    @Parameter(title: "Height") var height: Int?
    @Parameter(title: "Follow display resolution") var followDisplayResolution: Bool?
    @Parameter(title: "Frame rate") var fps: Int?
    @Parameter(title: "Follow display frame rate") var followDisplayFps: Bool?
    /// A display's picker name, or "window" for the display Serval's window
    /// is on. Two identical monitors share a name; the first match wins.
    @Parameter(title: "Display", optionsProvider: DisplayNameOptionsProvider()) var display: String?
    @Parameter(title: "Open streams") var launchMode: LaunchModeChoice?
    @Parameter(title: "HDR") var hdr: HDRModeChoice?
    @Parameter(title: "Codec") var codec: CodecChoice?
    @Parameter(title: "4:4:4 colour") var yuv444: Bool?
    @Parameter(title: "Audio") var audio: AudioConfigurationChoice?
    @Parameter(title: "Caracal Color") var caracalColor: Bool?
    @Parameter(title: "Caracal Chat") var caracalMic: Bool?
    @Parameter(title: "Remote bitrate on Wi-Fi") var applyRemoteBitrateOnWifi: Bool?
    @Parameter(title: "Show statistics") var showStatistics: Bool?
    @Parameter(title: "Advanced profiling") var advancedProfiling: Bool?
    @Parameter(title: "Hide in stream window") var hiddenElements: [StreamElement]?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let prefs = StreamPreferences.shared

        let fields: [Any?] = [width, height, followDisplayResolution, fps, followDisplayFps,
                              display, launchMode, hdr, codec, yuv444, audio,
                              caracalColor, caracalMic, applyRemoteBitrateOnWifi, showStatistics,
                              advancedProfiling, hiddenElements]
        guard fields.contains(where: { $0 != nil }) else {
            throw ServalIntentError.nothingToConfigure
        }

        // The whole request validates before anything is written: a configure
        // that saved half its fields and then threw would leave settings in a
        // state nobody asked for. Until this, an out-of-range resolution was
        // saved whole and only refused at the next stream start.
        if (width == nil) != (height == nil) {
            throw ServalIntentError.invalidConfiguration(
                "Width and height must be set together.")
        }
        if let width, let height {
            if followDisplayResolution == true {
                throw ServalIntentError.invalidConfiguration(
                    "A fixed width and height conflicts with following the display's resolution; set one or the other.")
            }
            guard (1...StreamLimits.maximumDimension).contains(width),
                  (1...StreamLimits.maximumDimension).contains(height) else {
                throw ServalIntentError.invalidConfiguration(
                    "Resolution must be 1–\(StreamLimits.maximumDimension) on each side, not \(width)×\(height).")
            }
        }
        if let fps {
            if followDisplayFps == true {
                throw ServalIntentError.invalidConfiguration(
                    "A fixed frame rate conflicts with following the display's frame rate; set one or the other.")
            }
            guard StreamLimits.frameRateRange.contains(fps) else {
                throw ServalIntentError.invalidConfiguration(
                    "Frame rate must be \(StreamLimits.frameRateRange.lowerBound)–\(StreamLimits.frameRateRange.upperBound), not \(fps).")
            }
        }
        if let hiddenElements, !hiddenElements.isEmpty,
           !(advancedProfiling ?? prefs.advancedProfiling) {
            throw ServalIntentError.needsAdvancedProfiling
        }
        let displayID = try display.map(Self.resolveDisplayID)

        // Apply through the same setters the Settings UI uses, then report
        // what was stored, read back from the preferences.
        var applied: [String] = []
        if let followDisplayResolution {
            prefs.matchesDisplay = followDisplayResolution
        }
        if let width, let height {
            prefs.resolution = StreamResolution(width: width, height: height)
            prefs.matchesDisplay = false
        }
        if let displayID {
            prefs.streamDisplayID = displayID
            applied.append("display=\(displayID == 0 ? "window" : (prefs.targetScreen?.pickerName ?? String(displayID)))")
        }
        if width != nil || followDisplayResolution != nil {
            let size = prefs.captureResolution
            applied.append(prefs.matchesDisplay
                ? "resolution=follow display (\(size.width)×\(size.height) right now)"
                : "resolution=\(size.width)×\(size.height)")
        }
        if let followDisplayFps {
            prefs.followDisplayFrameRate = followDisplayFps
        }
        if let fps {
            prefs.followDisplayFrameRate = false
            prefs.framesPerSecond = fps
        }
        if fps != nil || followDisplayFps != nil {
            applied.append(prefs.followDisplayFrameRate
                ? "fps=follow display (\(prefs.effectiveFramesPerSecond) right now)"
                : "fps=\(prefs.framesPerSecond)")
        }
        if let launchMode {
            prefs.launchMode = launchMode.value
            applied.append("open=\(prefs.launchMode.rawValue)")
        }
        if let hdr {
            prefs.hdrMode = hdr.value
            applied.append("hdr=\(prefs.hdrMode.rawValue)")
        }
        if let codec {
            prefs.codecPreference = codec.value
            applied.append("codec=\(prefs.codecPreference.rawValue)")
        }
        if let yuv444 {
            prefs.requestsYUV444 = yuv444
            applied.append("yuv444=\(prefs.requestsYUV444)")
        }
        if let audio {
            prefs.audioConfiguration = audio.value
            applied.append("audio=\(prefs.audioConfiguration.rawValue)")
        }
        if let caracalColor {
            prefs.caracalColor = caracalColor
            applied.append("caracalColor=\(prefs.caracalColor)")
        }
        // Reaches a running stream the same way the menu toggle does, so a
        // script sees the microphone it asked for. macOS shows its microphone
        // indicator either way.
        if let caracalMic {
            prefs.caracalMic = caracalMic
            AppModel.live?.activeStream?.setMicrophoneEnabled(caracalMic)
            applied.append("caracalMic=\(prefs.caracalMic)")
        }
        if let applyRemoteBitrateOnWifi {
            prefs.applyRemoteBitrateOnWifi = applyRemoteBitrateOnWifi
            applied.append("remoteBitrateOnWifi=\(prefs.applyRemoteBitrateOnWifi)")
        }
        if let showStatistics {
            prefs.showStatistics = showStatistics
            applied.append("stats=\(prefs.showStatistics)")
        }
        if let advancedProfiling {
            prefs.advancedProfiling = advancedProfiling
            applied.append("profiling=\(prefs.advancedProfiling)")
        }
        if let hiddenElements {
            prefs.hiddenElements = Set(hiddenElements)
            let names = prefs.hiddenElements.map(\.rawValue).sorted()
            applied.append("hide=\(names.isEmpty ? "none" : names.joined(separator: ","))")
        }
        let text = "Applied " + applied.joined(separator: ", ")
        return .result(value: text, dialog: "\(text)")
    }

    /// "window" (or the picker's "Window's display" row, or nothing) is
    /// display 0, the display Serval's window is on; anything else must name
    /// an attached screen. "main" and "Main display" are what that row used to
    /// be called, and scripts written then still work.
    @MainActor
    private static func resolveDisplayID(_ name: String) throws -> CGDirectDisplayID {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty
            || trimmed.caseInsensitiveCompare("window") == .orderedSame
            || trimmed.caseInsensitiveCompare("Window's display") == .orderedSame
            || trimmed.caseInsensitiveCompare("main") == .orderedSame
            || trimmed.caseInsensitiveCompare("Main display") == .orderedSame {
            return 0
        }
        if let match = NSScreen.screens.first(where: {
            $0.pickerName.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return match.displayID
        }
        let attached = NSScreen.screens.map(\.pickerName).joined(separator: ", ")
        throw ServalIntentError.invalidConfiguration(
            "No display named \(trimmed). Attached: \(attached). Use \"window\" for the display Serval's window is on.")
    }
}

// MARK: - Window

struct SetFullscreenIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Fullscreen"
    static let description = IntentDescription("Put the stream window into or out of fullscreen.")
    static let openAppWhenRun = true

    @Parameter(title: "Fullscreen") var enabled: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try await liveAppModel()
        guard let stream = model.activeStream else { throw ServalIntentError.noActiveStream }
        if enabled, !stream.canEnterFullscreen {
            throw stream.phase.isEnded ? ServalIntentError.streamEnded : ServalIntentError.streamStarting
        }
        stream.setFullscreen(enabled)
        return .result()
    }
}

struct ReleaseControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Release Control"
    static let description = IntentDescription("Release the pointer and keyboard from the running stream, the same as the Release Control menu command.")

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = try await liveAppModel()
        guard let stream = model.activeStream else { throw ServalIntentError.noActiveStream }
        // No streamStarting guard: releasing before capture began is a safe
        // no-op, the same reasoning that keeps the menu command enabled for
        // any active stream.
        stream.releasePointer()
        return .result()
    }
}

// MARK: - Diagnostics readout

enum DiagnosticsKind: String, CaseIterable, AppEnum {
    case liveStats
    case fullStats
    case lastSummary
    case streamState
    case elements

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Diagnostics"
    static let caseDisplayRepresentations: [DiagnosticsKind: DisplayRepresentation] = [
        .liveStats: "Live stats", .fullStats: "Full metrics",
        .lastSummary: "Latest attempt summary", .streamState: "Stream state",
        .elements: "Element switches",
    ]
}

struct GetDiagnosticsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Diagnostics"
    static let description = IntentDescription("Read the running stream's stats, what is on screen, or what the latest attempt came to, including a failed connect and across a relaunch.")

    @Parameter(title: "Which", default: .liveStats) var kind: DiagnosticsKind

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let text: String
        switch kind {
        case .liveStats:
            text = Self.liveStatsLine(try await streamingStream().statistics)
        case .fullStats:
            text = Self.fullMetrics(try await streamingStream().statistics)
        case .lastSummary:
            text = Self.latestAttemptReadout()
        case .streamState:
            text = Self.streamState(try await liveAppModel().activeStream)
        case .elements:
            text = Self.elementSwitches()
        }
        return .result(value: text, dialog: "\(text)")
    }

    /// The running stream, once it is actually streaming. Statistics are all
    /// zero until the first 1 Hz sample lands, so a readout during connect
    /// would answer "0 fps" about a stream that has not started — throwing
    /// ``ServalIntentError/streamStarting`` is the honest reply.
    @MainActor
    private func streamingStream() async throws -> StreamController {
        let model = try await liveAppModel()
        guard let stream = model.activeStream else { throw ServalIntentError.noActiveStream }
        guard !stream.phase.isEnded else { throw ServalIntentError.streamEnded }
        guard stream.phase.isStreaming else { throw ServalIntentError.streamStarting }
        return stream
    }

    /// Every part a cost measurement can switch, as `configure` would set it.
    @MainActor
    private static func elementSwitches() -> String {
        let preferences = StreamPreferences.shared
        var switches = StreamElement.allCases.map {
            ($0.rawValue, !preferences.hiddenElements.contains($0))
        }
        switches += [("stats", preferences.showStatistics), ("mic", preferences.caracalMic),
                     ("profiling", preferences.advancedProfiling), ("clip", StreamClip.isSaved)]
        return switches.map { "\($0.0)=\($0.1 ? 1 : 0)" }.joined(separator: " ")
    }

    /// What the stream window shows, in one line. Answers whatever the state,
    /// including no stream at all.
    @MainActor
    static func streamState(_ stream: StreamController?) -> String {
        guard let stream else { return "none" }
        let status = stream.status
        var parts = ["\(stream.host.name): \(status.title)"]
        if let detail = status.detail { parts.append(detail) }
        if let code = stream.endingCode { parts.append("code \(code)") }
        let actions = status.actions.map { String(describing: $0) }
        if !actions.isEmpty { parts.append("actions \(actions.joined(separator: ","))") }
        parts.append("streamed=\(stream.hasStreamed)")
        parts.append("interrupted=\(stream.isInterrupted)")
        parts.append("fullscreen=\(stream.isFullscreen)")
        parts.append("captured=\(stream.isPointerCaptured)")
        parts.append("mic=\(stream.isMicrophoneRunning)")
        parts.append("cursorHandoff=\(stream.isCursorHandoffEnabled)")
        return parts.joined(separator: " · ")
    }

    static func liveStatsLine(_ s: StreamStatistics) -> String {
        "\(s.framesPerSecond) fps, host \(round1(s.hostMilliseconds)) ms, net \(round1(s.networkMilliseconds)) ms, client \(round1(s.clientMilliseconds)) ms, queue \(s.queueDepth), drops \(s.droppedFrames)"
    }

    /// The HUD's measurements, one group per line. `serval://diagnostics?kind=full`
    /// prints the same text.
    static func fullMetrics(_ s: StreamStatistics) -> String {
        var lines = [
            "video: \(s.framesPerSecond) fps (received \(s.receivedFramesPerSecond)), drops \(s.droppedFrames), queue \(s.queueDepth) (worst \(s.worstQueueDepth))",
            "latency: host \(round1(s.hostMilliseconds)) ms (worst \(round1(s.worstHostMilliseconds))), net \(round1(s.networkMilliseconds)) ms, client \(round1(s.clientMilliseconds)) ms (worst \(round1(s.worstClientMilliseconds))), handoff \(round1(s.decodeMilliseconds)) ms",
            "audio: buffer \(round1(s.audioBufferMilliseconds)) ms (\(round1(s.audioBufferMinMilliseconds))–\(round1(s.audioBufferMaxMilliseconds)), target \(round1(s.audioBufferTargetMilliseconds))), lost \(s.lostAudioPackets), underruns \(s.audioUnderrunsInWindow)/s, starvations \(s.audioStarvationsInWindow)/s, trimmed \(s.audioFramesTrimmedInWindow)/s, overruns \(s.audioOverruns)",
            "input: age \(round1(s.inputAgeMilliseconds)) ms (worst \(round1(s.worstInputAgeMilliseconds))), waiting \(round1(s.inputWaitingMilliseconds)) ms, \(s.inputEventsPerSecond) events/s, motion \(s.motionSource.isEmpty ? "-" : s.motionSource), control stalls \(s.controlSendStalls), queue warnings \(s.inputQueueWarnings)",
            "app: main-thread stall \(round1(s.mainThreadStallMilliseconds)) ms",
            "hdr: requested \(s.hdrRequested), active \(s.hdrActive), EDR headroom \(round1(s.edrHeadroom))",
        ]
        if let rtt = s.roundTripMilliseconds {
            lines.append("network: rtt \(rtt) ms, jitter \(s.jitterMilliseconds.map(String.init) ?? "-") ms")
        }
        return lines.joined(separator: "\n")
    }

    /// What the latest attempt came to, from the durable record — a failed
    /// connect and the launch before this one included, which the SES-003
    /// app-log line never covered.
    static func latestAttemptReadout() -> String {
        guard let summary = SessionSummaryStore().load() else {
            return "No session has been attempted yet."
        }
        var parts = [
            "\(summary.outcome.rawValue) · \(summary.hostName) · \(summary.endedAt.formatted(date: .abbreviated, time: .shortened))",
        ]
        if summary.streamedSeconds > 0 {
            parts.append("\(Int(summary.streamedSeconds.rounded()))s streamed")
        }
        if let title = summary.endingTitle {
            parts.append(summary.endingCode.map { "\(title) [\($0)]" } ?? title)
        }
        if summary.outcome == .failed, let message = summary.endingMessage {
            parts.append(message)
        }
        if let statsLine = summary.statsLine {
            parts.append(statsLine)
        }
        return parts.joined(separator: " · ")
    }

    private static func round1(_ value: Double) -> String { String(format: "%.1f", value) }
}

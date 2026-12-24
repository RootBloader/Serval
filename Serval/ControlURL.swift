import AppKit
import Foundation
import MoonlightCore

/// The script door: `serval://<command>?<key>=<value>` runs the same code as
/// the App Intents, because macOS gives a script no way to fire an app's own
/// intents. `Scripts/serval-ctl.sh` is the wrapper; `INTENTS.md` lists the
/// commands and keys. Pairing and host removal are deliberately not here: a
/// URL any local process can open must not change the paired-host set.
///
/// `open` is fire-and-forget, so each reply is one `CTL-001` line in the app
/// log, `HH:mm:ss.SSS [CTL-001] <tag> <ok|error> <text>`, found by the tag the
/// caller passed. The app log is truncated at launch, so an old reply can't be
/// mistaken for a new one.
@MainActor
enum ControlURL {
    /// Routes one URL to ``handle(_:model:)``, waiting for the model if the
    /// URL is what launched the app.
    ///
    /// A cold launch delivers the URL before ``AppModel`` necessarily exists,
    /// so this borrows the wait the App Intents already use rather than
    /// dropping the command. A caller that never gets an answer cannot tell a
    /// lost URL from a slow one, so the timeout replies too.
    static func deliver(_ url: URL) {
        Task { @MainActor in
            guard let model = try? await liveAppModel() else {
                let tag = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "tag" }?.value ?? "-"
                reply(tag, .failure("Serval did not finish starting up in time"))
                return
            }
            await handle(url, model: model)
        }
    }

    static func handle(_ url: URL, model: AppModel) async {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return
        }
        let command = components.host ?? ""
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            query[item.name] = item.value
        }
        let tag = query["tag"] ?? "-"

        ServalLog.event(.control, "\(command) \(url.absoluteString)")
        if let known = knownKeys[command] {
            let unknown = query.keys.filter { $0 != "tag" && !known.contains($0) }.sorted()
            guard unknown.isEmpty else {
                let accepted = known.isEmpty ? "none" : known.sorted().joined(separator: " ")
                reply(tag, .failure(.init("\(command): unknown key(s) \(unknown.joined(separator: " ")); accepted: \(accepted)")))
                return
            }
        }
        switch command {
        case "configure":
            reply(tag, await configure(query))
        case "bitrate":
            reply(tag, await bitrate(query))
        case "controls":
            reply(tag, await controls(query))
        case "start":
            reply(tag, await start(query, model: model))
        case "reconnect":
            reply(tag, await reconnect())
        case "stop":
            reply(tag, await stop(query))
        case "fullscreen":
            reply(tag, await fullscreen(query))
        case "release":
            reply(tag, await release())
        case "wake":
            reply(tag, await wake(query, model: model))
        case "status":
            reply(tag, await status(query, model: model))
        case "diagnostics":
            reply(tag, await diagnostics(query))
        case "extensions":
            reply(tag, await extensions())
        case "record":
            reply(tag, await record(query))
        case "replay":
            reply(tag, await replay(query))
        default:
            reply(tag, .failure(.init("unknown command \(command); known: \(knownKeys.keys.sorted().joined(separator: " "))")))
        }
    }

    /// Every command and the keys it takes, besides `tag`. A key outside its
    /// command's set is an error, so a typo can't pass as a no-op.
    private static let knownKeys: [String: Set<String>] = [
        "configure": ["width", "height", "matchdisplay", "fps", "followfps", "display", "launchmode",
                      "vsync", "hdr", "codec", "yuv444", "audio", "color", "mic", "remotewifi",
                      "stats", "profiling", "hide"],
        "bitrate": ["scope", "preset", "kbps", "auto"],
        "controls": ["pointer", "gestures", "cursor", "clipboard", "startmenu"],
        "start": ["host", "fullscreen"],
        "reconnect": [],
        "stop": ["session"],
        "fullscreen": ["on"],
        "release": [],
        "wake": ["host"],
        "status": ["host", "refresh"],
        "diagnostics": ["kind"],
        "extensions": [],
        "record": ["seconds"],
        "replay": ["fullscreen"],
    ]

    /// Finds a saved host by name, case-insensitively, with the two failure
    /// texts every host-taking command shares.
    private static func savedHost(named hostName: String?, in model: AppModel,
                                  for command: String) -> Result<HostRecord, ControlError> {
        guard let hostName, !hostName.isEmpty else {
            return .failure(.init("\(command) needs host=<name>"))
        }
        guard let record = model.hosts.first(where: {
            $0.name.localizedCaseInsensitiveCompare(hostName) == .orderedSame
        }) else {
            // `liveAppModel()` has awaited startup by the time this runs, so an
            // empty list means no hosts are saved, not "still loading". Without
            // that wait, a background launch would answer "no host named
            // GAMING-PC" about a paired host sitting in hosts.json.
            return .failure(.init(model.hosts.isEmpty
                ? "no hosts are saved yet; pair a host in Serval first"
                : "no host named \(hostName)"))
        }
        return .success(record)
    }

    // MARK: - Commands

    private static func configure(_ query: [String: String]) async -> Result<String, ControlError> {
        // A value that is not a number is an error, not a missing key: the
        // parse below would drop `fps=abc` and the rest of the call would
        // still apply and report success.
        for key in ["width", "height", "fps"] {
            if let raw = query[key], Int(raw) == nil {
                return .failure(.init("\(key) must be a whole number, not \(raw)"))
            }
        }
        let intent = ConfigureStreamIntent()
        var recognized = false
        func flag(_ key: String) -> Bool? {
            guard let raw = query[key] else { return nil }
            recognized = true
            return raw != "0"
        }
        // Width and height reach the intent independently on purpose: one
        // without the other is the intent's "set together" error, not a field
        // to quietly drop.
        if let w = query["width"].flatMap(Int.init) { intent.width = w; recognized = true }
        if let h = query["height"].flatMap(Int.init) { intent.height = h; recognized = true }
        intent.followDisplayResolution = flag("matchdisplay")
        if let fps = query["fps"].flatMap(Int.init) { intent.fps = fps; recognized = true }
        intent.followDisplayFps = flag("followfps")
        if let name = query["display"] { intent.display = name; recognized = true }
        if let raw = query["launchmode"] {
            guard let choice = LaunchModeChoice(rawValue: raw) else {
                return .failure(.init("launchmode must be windowed or fullscreen"))
            }
            intent.launchMode = choice
            recognized = true
        }
        if let raw = query["hdr"] {
            guard let choice = HDRModeChoice(rawValue: raw) else {
                return .failure(.init("hdr must be auto, on, or off"))
            }
            intent.hdr = choice
            recognized = true
        }
        if let raw = query["codec"] {
            guard let choice = CodecChoice(rawValue: raw) else {
                return .failure(.init("codec must be automatic, h264, hevc, or av1"))
            }
            intent.codec = choice
            recognized = true
        }
        intent.yuv444 = flag("yuv444")
        if let raw = query["audio"] {
            guard let choice = AudioConfigurationChoice(rawValue: raw) else {
                return .failure(.init("audio must be stereo, surround51, or surround71"))
            }
            intent.audio = choice
            recognized = true
        }
        intent.caracalColor = flag("color")
        intent.caracalMic = flag("mic")
        intent.applyRemoteBitrateOnWifi = flag("remotewifi")
        intent.showStatistics = flag("stats")
        intent.advancedProfiling = flag("profiling")
        if let raw = query["hide"] {
            let names = raw == "none" ? [] : raw.split(separator: ",").map(String.init)
            let elements = names.compactMap(StreamElement.init(rawValue:))
            guard elements.count == names.count else {
                let known = StreamElement.allCases.map(\.rawValue).joined(separator: ", ")
                return .failure(.init("hide must be none, or any of \(known), separated by commas"))
            }
            intent.hiddenElements = elements
            recognized = true
        }

        // Older scripts send vsync, so it's accepted & changes nothing.
        guard recognized else {
            guard query["vsync"] != nil else { return .failure(.init("configure: no fields given")) }
            return .success("configure: vsync is ignored; every frame is timed to a display refresh")
        }
        do {
            return .success("configure: " + (try await intent.perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    /// `scope=local|remote|both` (both when absent) plus exactly one of
    /// `preset=quality|balanced|performance`, `kbps=<n>`, or `auto=1`.
    private static func bitrate(_ query: [String: String]) async -> Result<String, ControlError> {
        let intent = SetBitrateIntent()
        switch (query["scope"] ?? "both").lowercased() {
        case "local": intent.scope = .local
        case "remote": intent.scope = .remote
        case "both": intent.scope = .both
        default: return .failure(.init("scope must be local, remote, or both"))
        }
        if let raw = query["kbps"], Int(raw) == nil {
            return .failure(.init("kbps must be a number"))
        }
        let preset = query["preset"]
        let kbps = query["kbps"].flatMap(Int.init)
        let auto = query["auto"].map { $0 != "0" } ?? false
        guard [preset != nil, kbps != nil, auto].filter({ $0 }).count == 1 else {
            return .failure(.init("bitrate needs exactly one of preset=quality|balanced|performance, kbps=<n>, auto=1"))
        }
        if let preset {
            guard let choice = QualityPresetChoice(rawValue: preset) else {
                return .failure(.init("preset must be quality, balanced, or performance"))
            }
            intent.mode = .preset
            intent.preset = choice
        } else if let kbps {
            intent.mode = .custom
            intent.kbps = kbps
        } else {
            intent.mode = .automatic
        }
        do {
            return .success("bitrate: " + (try await intent.perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func start(_ query: [String: String], model: AppModel) async -> Result<String, ControlError> {
        let record: HostRecord
        switch savedHost(named: query["host"], in: model, for: "start") {
        case .failure(let error): return .failure(error)
        case .success(let found): record = found
        }
        let startInFullscreen = query["fullscreen"].map { $0 != "0" }
        let intent = StartStreamIntent()
        intent.host = ServalHostEntity(id: record.id, name: record.name)
        intent.startInFullscreen = startInFullscreen
        do {
            _ = try await intent.perform()
            let mode = startInFullscreen.map { " fullscreen=\($0)" } ?? ""
            return .success("start: Desktop on \(record.name)\(mode)")
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    /// `session=0` leaves the host's desktop session running, which is what an
    /// ended card's Done does; the default closes it, which is what Cancel and
    /// Stop Streaming do.
    private static func stop(_ query: [String: String]) async -> Result<String, ControlError> {
        let stopHostSession = query["session"].map { $0 != "0" } ?? true
        let intent = StopStreamIntent()
        intent.stopHostSession = stopHostSession
        do {
            _ = try await intent.perform()
            return .success("stop: session \(stopHostSession ? "closed" : "left running")")
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func reconnect() async -> Result<String, ControlError> {
        do {
            _ = try await ReconnectIntent().perform()
            return .success("reconnect: connecting")
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func fullscreen(_ query: [String: String]) async -> Result<String, ControlError> {
        let on = query["on"].map { $0 != "0" } ?? true
        let intent = SetFullscreenIntent()
        intent.enabled = on
        do {
            _ = try await intent.perform()
            return .success("fullscreen: \(on)")
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func release() async -> Result<String, ControlError> {
        do {
            _ = try await ReleaseControlIntent().perform()
            return .success("release: control released")
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func wake(_ query: [String: String], model: AppModel) async -> Result<String, ControlError> {
        let record: HostRecord
        switch savedHost(named: query["host"], in: model, for: "wake") {
        case .failure(let error): return .failure(error)
        case .success(let found): record = found
        }
        let intent = WakeHostIntent()
        intent.host = ServalHostEntity(id: record.id, name: record.name)
        do {
            return .success("wake: " + (try await intent.perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func status(_ query: [String: String], model: AppModel) async -> Result<String, ControlError> {
        let record: HostRecord
        switch savedHost(named: query["host"], in: model, for: "status") {
        case .failure(let error): return .failure(error)
        case .success(let found): record = found
        }
        let intent = GetHostStatusIntent()
        intent.host = ServalHostEntity(id: record.id, name: record.name)
        intent.refresh = query["refresh"].map { $0 != "0" } ?? true
        do {
            return .success("status: " + (try await intent.perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func controls(_ query: [String: String]) async -> Result<String, ControlError> {
        let intent = ConfigureControlsIntent()
        var recognized = false
        if let raw = query["pointer"] {
            guard let choice = PointerModeChoice(rawValue: raw) else {
                return .failure(.init("pointer must be relative or absolute"))
            }
            intent.pointerMode = choice
            recognized = true
        }
        if let raw = query["gestures"] {
            guard let choice = GestureMappingChoice(rawValue: raw) else {
                return .failure(.init("gestures must be scroll, touch, or disabled"))
            }
            intent.gestures = choice
            recognized = true
        }
        if let raw = query["cursor"] { intent.caracalCursor = raw != "0"; recognized = true }
        if let raw = query["clipboard"] { intent.caracalClipboard = raw != "0"; recognized = true }
        if let raw = query["startmenu"] { intent.suppressStartMenu = raw != "0"; recognized = true }
        guard recognized else { return .failure(.init("controls: no recognized fields")) }
        do {
            return .success("controls: " + (try await intent.perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func extensions() async -> Result<String, ControlError> {
        do {
            return .success("extensions: " + (try await GetExtensionStatusIntent().perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func intentMessage(_ error: any Error) -> String {
        if let intentError = error as? ServalIntentError {
            return String(localized: intentError.localizedStringResource)
        }
        return error.localizedDescription
    }

    private static func record(_ query: [String: String]) async -> Result<String, ControlError> {
        let intent = RecordClipIntent()
        intent.seconds = 5
        if let raw = query["seconds"] {
            guard let seconds = Int(raw) else { return .failure(.init("seconds must be a whole number, not \(raw)")) }
            intent.seconds = seconds
        }
        do {
            return .success("record: " + (try await intent.perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    private static func replay(_ query: [String: String]) async -> Result<String, ControlError> {
        let intent = PlayClipIntent()
        intent.startInFullscreen = query["fullscreen"].map { $0 != "0" }
        do {
            return .success("replay: " + (try await intent.perform().value ?? ""))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    /// `kind=live|full|summary|stream|elements`. Runs the intent & flattens its
    /// lines with ` | `, because a reply is one log line.
    private static func diagnostics(_ query: [String: String]) async -> Result<String, ControlError> {
        let kinds: [String: DiagnosticsKind] = ["live": .liveStats, "full": .fullStats,
                                                "summary": .lastSummary, "stream": .streamState,
                                                "elements": .elements]
        guard let kind = kinds[query["kind"] ?? "live"] else {
            return .failure(.init("kind must be live, full, summary, stream or elements"))
        }
        let intent = GetDiagnosticsIntent()
        intent.kind = kind
        do {
            let text = try await intent.perform().value ?? ""
            return .success(text.replacingOccurrences(of: "\n", with: " | "))
        } catch {
            return .failure(.init(intentMessage(error)))
        }
    }

    // MARK: - Replies

    struct ControlError: Error, ExpressibleByStringInterpolation {
        let text: String
        init(_ text: String) { self.text = text }
        init(stringLiteral value: String) { self.text = value }
    }

    /// Writes one tagged reply into the app log, and nowhere else.
    ///
    /// The reader is `Scripts/serval-ctl.sh`, which greps `serval.log` for
    /// ` <tag> ` with surrounding spaces. The command echo above carries the
    /// same tag as `?tag=` or `&tag=` inside the URL, with no leading space, so
    /// it cannot be mistaken for the reply.
    private static func reply(_ tag: String, _ result: Result<String, ControlError>) {
        switch result {
        case .success(let message): ServalLog.event(.control, "\(tag) ok \(message)")
        case .failure(let error): ServalLog.event(.control, "\(tag) error \(error.text)")
        }
    }
}

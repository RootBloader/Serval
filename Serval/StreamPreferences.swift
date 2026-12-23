import CoreGraphics
import Foundation
import IOKit
import MoonlightCore
import Observation
import SwiftUI

/// How a stream window opens.
enum StreamLaunchMode: String, CaseIterable, Identifiable, Sendable {
    case windowed
    case fullscreen

    var id: String { rawValue }

    var label: String {
        switch self {
        case .windowed: "In a window"
        case .fullscreen: "Fullscreen"
        }
    }
}

/// A one-tap bitrate for one network scope. A preset sets only the bitrate, and
/// it sets it per scope: the on-this-network number and the away-from-home
/// number each carry their own preset, the same way the two bitrates are
/// already stored apart. Codec is not touched by a preset; it stays a single
/// global control.
///
/// Only the preset is stored, not a flattened copy of the number it means: a
/// preset whose numbers later improve then improves for everyone who picked it,
/// instead of leaving them on a copy of what it used to mean.
enum QualityPreset: String, CaseIterable, Identifiable {
    /// 325 Mbps.
    case quality
    /// 50 Mbps.
    case balanced
    /// 15 Mbps.
    case performance
    /// The bitrate is whatever the field for the scope is set to.
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .quality: "Quality"
        case .balanced: "Balanced"
        case .performance: "Performance"
        case .custom: "Custom"
        }
    }

    /// The bitrate this preset writes, in kbps, or nil for `custom`, which is
    /// defined by whatever the scope's bitrate currently is.
    var configuration: Int? {
        switch self {
        case .quality: 325_000
        case .balanced: 50_000
        case .performance: 15_000
        case .custom: nil
        }
    }

    /// The preset a single scope's bitrate amounts to, so setting that scope's
    /// bitrate to a preset's number by hand selects the preset rather than
    /// sitting on Custom. Per scope: each scope matches on its own bitrate.
    static func matching(bitrateKbps: Int) -> QualityPreset {
        for preset in [QualityPreset.quality, .balanced, .performance] {
            if preset.configuration == bitrateKbps {
                return preset
            }
        }
        return .custom
    }
}

/// Copy for video controls in Settings > Stream.
enum StreamSettingsCopy {
    /// The full story, for Settings > Stream.
    static let caracalColor =
        "Sends this screen's color profile to Windows for the session, and decodes the desktop with the curve Windows drew it with. HDR streams also pin the Windows SDR brightness to the level this Mac expects (non-Apple displays; Apple panels set their own white level). Windows content wider than sRGB still clamps to sRGB on an SDR stream."
    /// The full story, for Settings > Stream.
    static let caracalMic =
        "Which microphone Caracal Chat sends. It arrives on the PC as the Steam Streaming Microphone, so Discord, games and other apps can use it. The PC needs that driver, which Caracal installs from Steam's files. Mono, like any microphone. Turn it on under Quick settings."
}

extension HDRMode {
    /// The menu label. Kept in the app layer so the Core type carries no UI
    /// copy.
    var label: String {
        switch self {
        case .auto: "Automatic"
        case .on: "Always on"
        case .off: "Off"
        }
    }
}

extension CodecPreference {
    /// The menu label. Kept in the app layer so the Core type carries no UI
    /// copy.
    var label: String {
        switch self {
        case .automatic: "Automatic"
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .av1: "AV1"
        }
    }
}

extension AudioConfiguration {
    /// The menu label. Kept in the app layer so the Core type carries no UI
    /// copy.
    var label: String {
        switch self {
        case .stereo: "Stereo"
        case .surround51: "5.1 surround"
        case .surround71: "7.1 surround"
        }
    }
}

/// Settings that outlive a session, in `UserDefaults`.
///
/// Deliberately small. Quality, bitrate, codec and per-host overrides are a
/// later settings scene; what lives here is only what a user needs on day one.
@MainActor
@Observable
final class StreamPreferences {
    static let shared = StreamPreferences()

    private enum Key {
        static let launchMode = "stream.launchMode"
        static let showStatistics = "stream.showStatistics"
        static let advancedProfiling = "stream.advancedProfiling"
        static let framesPerSecond = "stream.framesPerSecond"
        static let followDisplayFrameRate = "stream.followDisplayFrameRate"
        static let width = "stream.width"
        static let height = "stream.height"
        static let matchesDisplay = "stream.matchesDisplay"
        static let displayID = "stream.displayID"
        static let localBitrate = "stream.bitrateKbps.local"
        static let remoteBitrate = "stream.bitrateKbps.remote"
        static let hdrMode = "stream.hdrMode"
        static let codecPreference = "stream.codecPreference"
        static let requestsYUV444 = "stream.requestsYUV444"
        static let vSyncEnabled = "stream.vSyncEnabled"
        static let audioConfiguration = "stream.audioConfiguration"
        static let localQualityPreset = "stream.qualityPreset.local"
        static let remoteQualityPreset = "stream.qualityPreset.remote"
        static let applyRemoteBitrateOnWifi = "stream.applyRemoteBitrateOnWifi"
        static let caracalColor = "stream.caracalColor"
        static let caracalMic = "stream.caracalMic"
        static let micDeviceUID = "stream.micDeviceUID"
        static let xboxThreeSixtyVoice = "stream.xboxThreeSixtyVoice"
        /// Deliberately has no UI. See ``hdrReferenceWhiteNitsOverride``.
        static let hdrReferenceWhiteNits = "stream.hdrReferenceWhiteNits"
    }

    /// What the window becomes once a stream is actually running. It never
    /// decides what the window opens as: connecting always happens in a
    /// window, whatever this says.
    var launchMode: StreamLaunchMode {
        didSet { defaults.set(launchMode.rawValue, forKey: Key.launchMode) }
    }

    /// The floating overlay. Off until the user asks for it.
    var showStatistics: Bool {
        didSet { defaults.set(showStatistics, forKey: Key.showStatistics) }
    }

    /// Enables per-second logs, the 40 Hz stall probe and profiling tiles
    /// for the next stream. Summary and app logs run independently.
    var advancedProfiling: Bool {
        didSet { defaults.set(advancedProfiling, forKey: Key.advancedProfiling) }
    }

    /// Whether the host is told what SDR white level to render at, so the
    /// streamed Windows desktop and this Mac's desktop show the same white.
    ///
    /// On by default, because it is a correctness fix rather than a taste
    /// setting, and because ``displayNormalisesPQ(_:)`` already stops it
    /// applying anywhere the value is not known to be right.
    var caracalColor: Bool {
        didSet { defaults.set(caracalColor, forKey: Key.caracalColor) }
    }

    /// Whether this Mac's microphone is sent to the host while streaming.
    ///
    /// Off by default, and deliberately so. Everything else in Quick settings
    /// changes how the stream looks or behaves; this one turns on a microphone
    /// and sends it to another machine, which is not something to inherit from
    /// a default.
    var caracalMic: Bool {
        didSet { defaults.set(caracalMic, forKey: Key.caracalMic) }
    }

    /// The Core Audio UID of the chosen microphone, or nil to follow the
    /// system default input.
    ///
    /// A UID rather than an `AudioDeviceID`, for the same reason the display
    /// picker stores a display ID rather than an index: the numeric handle is
    /// reassigned freely as devices come and go, and a preference has to
    /// survive unplugging the interface it names.
    var micDeviceUID: String? {
        didSet { defaults.set(micDeviceUID, forKey: Key.micDeviceUID) }
    }

    /// Whether outgoing microphone audio gets the Xbox 360 party chat
    /// treatment. Configured in Settings > Stream > Audio.
    var xboxThreeSixtyVoice: Bool {
        didSet { defaults.set(xboxThreeSixtyVoice, forKey: Key.xboxThreeSixtyVoice) }
    }

    /// A hand-set replacement for ``normalisedPQReferenceWhiteNits``, absent
    /// unless someone writes it.
    ///
    /// No UI, on purpose. A brightness control for the streamed desktop would
    /// be a setting whose only correct value is one the app can compute, so
    /// exposing it invites people to hand-correct a mis-classified display and
    /// then carry that correction into setups where it is wrong. As a defaults
    /// key it costs nothing and means the first report from a panel that
    /// disagrees is diagnosed with one `defaults write` instead of a build.
    ///
    ///     defaults write com.rootbloader.serval stream.hdrReferenceWhiteNits -int 203
    var hdrReferenceWhiteNitsOverride: Int? {
        guard defaults.object(forKey: Key.hdrReferenceWhiteNits) != nil else { return nil }
        let raw = defaults.integer(forKey: Key.hdrReferenceWhiteNits)
        // Windows accepts 80...480; anything outside it would be clamped there
        // anyway, and silently sending a value the host cannot honour would
        // read as the override being ignored.
        return raw >= 80 && raw <= 480 ? raw : nil
    }

    /// When to stream in HDR. Defaults to AUTO: HDR engages only when this
    /// Mac's display can show it and the host can send it, and falls back to
    /// SDR otherwise. `on` forces HDR even onto an SDR panel, where the system
    /// tone-maps it; `off` never asks for it.
    var hdrMode: HDRMode {
        didSet { defaults.set(hdrMode.rawValue, forKey: Key.hdrMode) }
    }

    /// Which codec to ask the host for. Defaults to AUTOMATIC, which offers
    /// every codec this Mac and the host share and lets the host pick the newest
    /// it can encode. Forcing one narrows the offer to that family; if either end
    /// cannot do the forced codec, ``VideoFormatNegotiation`` falls back to
    /// automatic rather than sending an empty format set.
    var codecPreference: CodecPreference {
        didSet { defaults.set(codecPreference.rawValue, forKey: Key.codecPreference) }
    }

    private var storedLocalQualityPreset: QualityPreset
    private var storedRemoteQualityPreset: QualityPreset

    /// Uses the Away-from-home bitrate whenever the route carrying a new
    /// stream is Wi-Fi. Off keeps the address-based LAN/internet split.
    var applyRemoteBitrateOnWifi: Bool {
        didSet { defaults.set(applyRemoteBitrateOnWifi, forKey: Key.applyRemoteBitrateOnWifi) }
    }

    /// The preset for a scope, picked by where the host is. Shaped like
    /// ``bitrateKbps(for:)``: two stored fields, one per scope.
    func qualityPreset(for scope: NetworkScope) -> QualityPreset {
        switch scope {
        case .local: storedLocalQualityPreset
        case .remote: storedRemoteQualityPreset
        }
    }

    /// Sets a preset for one scope, and writes ONLY that scope's bitrate: never
    /// the codec, never the other scope. Custom writes no bitrate, so picking it
    /// keeps whatever number the scope already has and lets the field edit it.
    func setQualityPreset(_ preset: QualityPreset, scope: NetworkScope) {
        switch scope {
        case .local: storedLocalQualityPreset = preset
        case .remote: storedRemoteQualityPreset = preset
        }
        defaults.set(preset.rawValue, forKey: Self.qualityPresetKey(for: scope))
        if let bitrateKbps = preset.configuration {
            setBitrate(bitrateKbps, scope: scope)
        }
    }

    private static func qualityPresetKey(for scope: NetworkScope) -> String {
        switch scope {
        case .local: Key.localQualityPreset
        case .remote: Key.remoteQualityPreset
        }
    }

    /// Whether to ask for 4:4:4 chroma. On by default; the ordinary stream is
    /// 4:2:0, which carries colour at a quarter of the brightness detail, so
    /// coloured text and thin lines smear. This is a per-stream request like
    /// HDR: when the host and this Mac share a 4:4:4 profile the stream is 4:4:4,
    /// otherwise ``VideoFormatNegotiation`` degrades to 4:2:0 rather than
    /// failing. Was a per-host toggle; it belongs with the other stream requests.
    var requestsYUV444: Bool {
        didSet { defaults.set(requestsYUV444, forKey: Key.requestsYUV444) }
    }

    /// Moonlight-Qt's frame-pacing switch. On waits for the target display's
    /// next refresh before presenting; off presents decoded frames as they
    /// arrive. Applies to the next stream and defaults off.
    var vSyncEnabled: Bool {
        didSet { defaults.set(vSyncEnabled, forKey: Key.vSyncEnabled) }
    }

    /// Channel layout to ask the host for. Defaults to STEREO, which every host
    /// sends and Core Audio decodes on its own. 5.1 and 7.1 ask the host for
    /// several coupled Opus streams that libopus decodes; a host that cannot
    /// encode the surround the request asks for sends stereo instead, and the
    /// renderer builds its graph from whatever channel count actually arrives,
    /// so the picture the user gets is clean stereo rather than a broken
    /// multichannel one.
    var audioConfiguration: AudioConfiguration {
        didSet { defaults.set(audioConfiguration.rawValue, forKey: Key.audioConfiguration) }
    }

    /// Frame rate to ask the host for.
    ///
    /// The host encodes at whatever this says, so it costs bandwidth and host
    /// GPU time as well as deciding smoothness. Defaults to this Mac's refresh
    /// rate, which is the rate at which frames can actually be shown; asking
    /// for more than the display can present is work the host does for nothing.
    /// Clamped on the way in, through a computed accessor rather than a
    /// `didSet`.
    ///
    /// Writing to a property from inside its own `didSet` is a no-op for a
    /// plain stored property, but `@Observable` rewrites these into computed
    /// properties over a backing store, so the write re-enters the setter and
    /// recurses until the stack is gone. It crashed the app on 20,891 levels
    /// of `framesPerSecond.setter`, and the trigger was simply typing in the
    /// settings field.
    var framesPerSecond: Int {
        get { storedFramesPerSecond }
        set {
            let clamped = Self.clamp(newValue)
            storedFramesPerSecond = clamped
            defaults.set(clamped, forKey: Key.framesPerSecond)
        }
    }

    private var storedFramesPerSecond: Int

    /// Whether the frame rate follows the display the stream opens on rather
    /// than the hand-set number. Same backing-store shape as
    /// `framesPerSecond`; see the recursion note above.
    var followDisplayFrameRate: Bool {
        get { storedFollowDisplayFrameRate }
        set {
            storedFollowDisplayFrameRate = newValue
            defaults.set(newValue, forKey: Key.followDisplayFrameRate)
        }
    }

    private var storedFollowDisplayFrameRate: Bool

    /// What the display the stream will open on can actually show, read live
    /// so docking, moving displays, or changing a refresh rate is current by
    /// the next look. The same display the pacing refresh and HDR capability
    /// already come from.
    var displayFrameRate: Int {
        displayFrameRate(on: targetScreen)
    }

    func displayFrameRate(on screen: NSScreen?) -> Int {
        screen?.maximumFramesPerSecond ?? 60
    }

    /// The rate a stream launched right now would ask the host to encode at.
    /// Read at stream start, so every launch picks up the current display
    /// state; a running stream keeps the rate it negotiated.
    var effectiveFramesPerSecond: Int {
        effectiveFramesPerSecond(on: targetScreen)
    }

    func effectiveFramesPerSecond(on screen: NSScreen?) -> Int {
        followDisplayFrameRate ? displayFrameRate(on: screen) : framesPerSecond
    }

    /// The rates worth having one click away. A slider snaps to these; the
    /// field beside it takes anything in range for a host or display that
    /// wants something else.
    static let commonFrameRates = [30, 48, 60, 75, 85, 90, 100, 120, 144, 165, 185, 240]

    static let frameRateRange = StreamLimits.frameRateRange

    static func clamp(_ rate: Int) -> Int {
        min(max(rate, frameRateRange.lowerBound), frameRateRange.upperBound)
    }

    /// Video bitrate for streams that stay on the LAN, in kilobits per
    /// second, including the roughly 20% the protocol spends on error
    /// correction.
    ///
    /// This is the setting that decides whether a stream looks compressed.
    /// 3440x1440 at 240 fps carries 4.9 million pixels 240 times a second, and
    /// the old fixed 20 Mbps gave that about 83 kilobits per frame, which is
    /// not enough for anything with motion in it.
    ///
    /// Zero means "follow the resolution and frame rate", which is what a fresh
    /// installation does until somebody enters a rate or picks a preset.
    var localBitrateKbps: Int {
        get { bitrate(stored: storedLocalBitrateKbps, scope: .local, on: targetScreen) }
        set { setBitrate(newValue, scope: .local) }
    }

    /// Video bitrate for streams that leave the LAN. Separate from the local
    /// one because the two are limited by different things: the LAN by the
    /// encoder, the internet by whatever the uplink can actually sustain.
    /// Sharing one number meant every trip away from home started by turning
    /// the LAN setting down and every trip back by putting it up again.
    var remoteBitrateKbps: Int {
        get { bitrate(stored: storedRemoteBitrateKbps, scope: .remote, on: targetScreen) }
        set { setBitrate(newValue, scope: .remote) }
    }

    private var storedLocalBitrateKbps: Int
    private var storedRemoteBitrateKbps: Int

    /// The bitrate to use for a host, picked by where that host is.
    func bitrateKbps(for scope: NetworkScope) -> Int {
        bitrateKbps(for: scope, on: targetScreen)
    }

    /// The same, for a stream sized for `screen`: an automatic bitrate follows
    /// that display's resolution and frame rate.
    func bitrateKbps(for scope: NetworkScope, on screen: NSScreen?) -> Int {
        bitrate(stored: stored(for: scope), scope: scope, on: screen)
    }

    /// Whether this scope is following the resolution and frame rate rather
    /// than a number somebody picked.
    func bitrateIsAutomatic(for scope: NetworkScope) -> Bool {
        stored(for: scope) == 0
    }

    /// Puts a scope back to following the resolution and frame rate.
    func useRecommendedBitrate(for scope: NetworkScope) {
        switch scope {
        case .local: storedLocalBitrateKbps = 0
        case .remote: storedRemoteBitrateKbps = 0
        }
        defaults.set(0, forKey: Self.bitrateKey(for: scope))
        reconcileQualityPreset(for: scope)
    }

    private func stored(for scope: NetworkScope) -> Int {
        switch scope {
        case .local: storedLocalBitrateKbps
        case .remote: storedRemoteBitrateKbps
        }
    }

    private func bitrate(stored: Int, scope: NetworkScope,
                         on screen: NSScreen?) -> Int {
        stored > 0
            ? stored
            : Self.recommendedBitrate(for: captureResolution(on: screen),
                                      fps: effectiveFramesPerSecond(on: screen),
                                      scope: scope)
    }

    private func setBitrate(_ value: Int, scope: NetworkScope) {
        let clamped = min(max(value, Self.bitrateRange.lowerBound), Self.bitrateRange.upperBound)
        switch scope {
        case .local: storedLocalBitrateKbps = clamped
        case .remote: storedRemoteBitrateKbps = clamped
        }
        defaults.set(clamped, forKey: Self.bitrateKey(for: scope))
        reconcileQualityPreset(for: scope)
    }

    private static func bitrateKey(for scope: NetworkScope) -> String {
        switch scope {
        case .local: Key.localBitrate
        case .remote: Key.remoteBitrate
        }
    }

    /// Keeps one scope's stored preset honest after that scope's bitrate moves
    /// on its own: the field or the Auto button.
    ///
    /// This can write `setQualityPreset`, whose body writes the bitrate back,
    /// which lands here again through `setBitrate`. It settles because a preset
    /// write that already matches returns without reassigning, and Custom writes
    /// no bitrate: the same recursion guard `InputPreferences.reconcilePreset()`
    /// uses for the trackpad preset. Each scope reconciles independently, so
    /// moving the LAN bitrate never touches the away preset.
    private func reconcileQualityPreset(for scope: NetworkScope) {
        // A scope on automatic never matches a preset, even when the number the
        // display works out to equals a preset's. Matching would set the preset,
        // whose setter stores that number, and the scope would stop following the
        // display without anybody touching it. A preset writes a fixed number, so
        // an automatic scope is Custom by definition.
        let matched = bitrateIsAutomatic(for: scope)
            ? QualityPreset.custom
            : QualityPreset.matching(bitrateKbps: bitrateKbps(for: scope))
        guard matched != qualityPreset(for: scope) else { return }
        setQualityPreset(matched, scope: scope)
    }

    /// 500 Mbps, matching moonlight-qt.
    ///
    /// The 100,000 kbps clamp in `SdpGenerator.c` is real but applies only to
    /// the GeForce Experience attributes, which are built from a local
    /// `adjustedBitrate`. The Sunshine-only attribute two lines below it,
    /// `x-ml-video.configuredBitrateKbps`, is written from `StreamConfig.bitrate`
    /// directly and carries the full request. Sunshine derives its encoder
    /// bitrate from that one: it subtracts an audio allowance, subtracts 500
    /// kbps for packet and control overhead, and applies a warp factor. So the
    /// number set here reaches the encoder intact on a Sunshine host.
    static let bitrateRange = StreamLimits.bitrateRangeKbps

    /// What a resolution and frame rate actually want.
    ///
    /// Scaled from 20 Mbps at 1080p60, linear in pixel count and sub-linear in
    /// frame rate, since consecutive frames at a high rate differ less and so
    /// compress better. Same shape moonlight-qt uses. Remote streams stop at
    /// 30 Mbps, which is above what most home uplinks hold and well under what
    /// would just add loss.
    static func recommendedBitrate(for resolution: StreamResolution, fps: Int,
                                   scope: NetworkScope = .local) -> Int {
        let pixels = Double(resolution.width * resolution.height)
        let baseline = Double(1920 * 1080)
        let rate = 20_000.0 * (pixels / baseline) * pow(Double(fps) / 60, 0.75)
        let ceiling = scope == .remote ? 30_000 : bitrateRange.upperBound
        return min(max(Int(rate.rounded()), bitrateRange.lowerBound), ceiling)
    }

    /// An explicit resolution to ask the host for, used only when
    /// ``matchesDisplay`` is off.
    ///
    /// The client picks this, as moonlight-qt does: the host scales its capture
    /// to whatever is requested, so it decides bandwidth, host encoder load and
    /// how much detail survives. When ``matchesDisplay`` is on, the size sent is
    /// derived from the target display instead, through ``captureResolution``,
    /// and this value is ignored.
    var resolution: StreamResolution {
        didSet {
            defaults.set(resolution.width, forKey: Key.width)
            defaults.set(resolution.height, forKey: Key.height)
        }
    }

    /// Whether the capture size follows the target display rather than a size
    /// somebody typed. On by default, because the display already knows the
    /// answer: the most pixels it can show, which is the smaller of its panel
    /// grid and the framebuffer macOS draws into it. See
    /// ``StreamResolution/matched(on:)``.
    var matchesDisplay: Bool {
        didSet { defaults.set(matchesDisplay, forKey: Key.matchesDisplay) }
    }

    /// Which display a fullscreen stream opens on, and whose size and refresh a
    /// matched stream follows. `0` means the display Serval's window is on,
    /// which is also the fallback when the stored display is no longer
    /// attached.
    var streamDisplayID: CGDirectDisplayID {
        didSet { defaults.set(Int(streamDisplayID), forKey: Key.displayID) }
    }

    /// Serval's one main window, which a stream turns into. Set once, when
    /// the app delegate builds it.
    ///
    /// Held so that "the window's display" means this window. `NSScreen.main`
    /// is the display of whatever window has keyboard focus and, when no Serval
    /// window has it, the menu bar's display. With focus on a laptop's built-in
    /// panel while the start waits on the host, a stream whose window sits on a
    /// 3440x1440 display would ask for the panel's 2560x1664 and 60 Hz.
    @ObservationIgnored weak var mainWindow: NSWindow?

    /// A display a stream is sized for, and how it was picked.
    ///
    /// Held by ID rather than as a screen object, because a stream keeps it
    /// across attempts and attaching or removing a display can replace every
    /// `NSScreen` in the list.
    struct StreamDisplay: Equatable {
        enum Source: String {
            /// The display picked in Settings, attached.
            case pinned
            /// The display the main window is on.
            case window
            /// No main window yet, which is a start that arrives before the
            /// app delegate has built one. The display with keyboard focus.
            case fallback
        }

        let id: CGDirectDisplayID
        let source: Source

        /// The attached screen with this ID, nil once it has been unplugged.
        var screen: NSScreen? {
            guard id != 0 else { return nil }
            return NSScreen.screens.first { $0.displayID == id }
        }

        /// For the log.
        var logName: String {
            "\(screen?.pickerName ?? "display \(id)") (\(source.rawValue))"
        }
    }

    /// The display a stream started now is sized for, and why.
    func streamDisplay() -> StreamDisplay {
        if streamDisplayID != 0,
           NSScreen.screens.contains(where: { $0.displayID == streamDisplayID }) {
            return StreamDisplay(id: streamDisplayID, source: .pinned)
        }
        if let screen = mainWindow?.screen {
            return StreamDisplay(id: screen.displayID, source: .window)
        }
        return StreamDisplay(id: NSScreen.main?.displayID ?? 0, source: .fallback)
    }

    /// The screen a stream started now would target.
    var targetScreen: NSScreen? {
        streamDisplay().screen ?? NSScreen.main
    }

    // MARK: - Display HDR capability

    /// Whether this screen can show HDR right now: one live read at stream
    /// start, with nothing cached.
    ///
    /// The floor is a noise margin, not a judgement about picture quality.
    /// Measured on one display with one toggle: potential reads 9.9349 with HDR
    /// on in System Settings and exactly 1.0000 with it off. So `potential`
    /// tracks the System Settings switch rather than the panel's fixed
    /// capability, and "above 1" already means "EDR is available on this screen
    /// this moment", which is the question being asked.
    ///
    /// 1.05 rather than 1.0 because an SDR-only panel has been observed
    /// reporting a whisker over 1. Nothing above that whisker is rejected:
    /// deciding a display's HDR is too weak to bother with is not this code's
    /// job, and a wrong guess is cheap now that SDR-in-Rec.2020 tags truthfully
    /// and a needless HDR request degrades to a correct SDR picture.
    ///
    /// One case this cannot distinguish: an SDR panel and an HDR panel with
    /// the toggle off both read 1.0. `.auto` falls to SDR for both, which is
    /// right; only a user forcing HDR on sees the difference.
    func resolveDisplayHDRCapability(_ screen: NSScreen?) -> Bool {
        (screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1.05
    }

    // MARK: - Caracal Color

    /// The PQ luminance macOS maps to SDR white on a display it normalises,
    /// which is what Windows must render its desktop white at for the two to
    /// match. See ``displayNormalisesPQ(_:)`` for which displays that covers.
    ///
    /// Measured two independent ways on the same display. A synthetic PQ ramp
    /// composited through `AVSampleBufferDisplayLayer` put the divisor at
    /// 200.13 nits, constant to ±1.1 across a 40× range of encoded levels,
    /// across nine brightness settings, and across two granted headrooms
    /// differing by 2.77×. Then through the real stream: with Windows pinned
    /// here, a streamed white patch and a native SDR white patch placed edge to
    /// edge showed no visible seam.
    ///
    /// Not 203, which is BT.2408's content-side reference white and CoreImage's
    /// *offscreen* PQ decode; the on-screen compositor measured 200. The 1.5%
    /// between them is 0.02 stops, so either ships fine. Not 100, which is
    /// AppKit's headroom-model floor in `potential = peak / 100` and a
    /// different constant for a different job — encoding at 100 renders the
    /// streamed desktop a full stop dark.
    ///
    /// Expected to hold for every normalised display rather than just the one
    /// measured, because macOS normalises *because* it has no calibration for
    /// the panel: a divisor it cannot derive from the display must be a
    /// compositor constant. `stream.hdrReferenceWhiteNits` overrides it if a
    /// panel ever disagrees.
    static let normalisedPQReferenceWhiteNits = 200

    /// Whether macOS normalises PQ against a fixed reference white on this
    /// screen, which decides whether Caracal Color has a constant to send.
    ///
    /// Two behaviours, both measured:
    ///
    /// - **Third-party HDR display.** macOS emits PQ to a panel it has not
    ///   calibrated and normalises against a fixed divisor, so one value lands
    ///   streamed white on SDR white and stays there at every brightness.
    /// - **Apple panel.** macOS drives the panel's absolute luminance and
    ///   composites PQ near-absolutely, so the matching value is the display's
    ///   current SDR white in nits and moves with the brightness slider. On an
    ///   M2 Air at half brightness that was around 280 nits; at full brightness
    ///   it exceeded the 480 nits Windows can be set to at all. Tracking it
    ///   would need SDR white in nits, which no public API reports, so Caracal
    ///   Color stays out of the way here rather than shipping a derivation that
    ///   would desync in ways nobody could debug.
    ///
    /// The rule itself is ``DisplayPQHandling/forDisplay(isBuiltin:vendorID:)``,
    /// in Core so it can be tested; this only reads the screen. A nil screen
    /// resolves to `false`, which sends nothing — the safe direction, since a
    /// value the display does not want is visible and a missing one is what
    /// happens today.
    func displayNormalisesPQ(_ screen: NSScreen?) -> Bool {
        guard let id = screen?.displayID else { return false }
        return DisplayPQHandling.forDisplay(
            isBuiltin: CGDisplayIsBuiltin(id) != 0,
            vendorID: CGDisplayVendorNumber(id)) == .normalised
    }

    /// The SDR white level to ask the host for, or nil when this stream must
    /// not ask at all.
    ///
    /// Every condition is read live at stream start rather than when the
    /// toggle was set: the setting can be switched on beside an external
    /// display and the stream then launched on the built-in, and the answer
    /// has to follow the display the stream actually opens on.
    func caracalColorWhiteLevel(for screen: NSScreen?,
                                requestsHDR: Bool) -> Int? {
        guard caracalColor, requestsHDR, displayNormalisesPQ(screen) else { return nil }
        return hdrReferenceWhiteNitsOverride ?? Self.normalisedPQReferenceWhiteNits
    }

    /// The capture size to actually request.
    ///
    /// When ``matchesDisplay`` is on this is the target display's own size;
    /// otherwise it is the explicit ``resolution``. Read at stream start, so a
    /// launch after docking a monitor or changing its mode asks for what that
    /// display shows now.
    var captureResolution: StreamResolution {
        captureResolution(on: targetScreen)
    }

    func captureResolution(on screen: NSScreen?) -> StreamResolution {
        matchesDisplay ? StreamResolution.matched(on: screen) : resolution
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        launchMode = (defaults.string(forKey: Key.launchMode)
            .flatMap(StreamLaunchMode.init(rawValue:))) ?? .windowed
        showStatistics = defaults.object(forKey: Key.showStatistics) as? Bool ?? false
        advancedProfiling = defaults.bool(forKey: Key.advancedProfiling)
        caracalColor = defaults.object(forKey: Key.caracalColor) as? Bool ?? true
        // Off unless the user turned it on. See the property.
        caracalMic = defaults.object(forKey: Key.caracalMic) as? Bool ?? false
        micDeviceUID = defaults.string(forKey: Key.micDeviceUID)
        xboxThreeSixtyVoice = defaults.object(forKey: Key.xboxThreeSixtyVoice) as? Bool ?? false
        hdrMode = (defaults.string(forKey: Key.hdrMode)
            .flatMap(HDRMode.init(rawValue:))) ?? .auto
        codecPreference = (defaults.string(forKey: Key.codecPreference)
            .flatMap(CodecPreference.init(rawValue:))) ?? .automatic
        // On by default: Caracal hosts encode 4:4:4, desktop text is the
        // main content, and a host with no shared 4:4:4 profile degrades to
        // the ordinary 4:2:0 set in negotiation rather than failing.
        requestsYUV444 = defaults.object(forKey: Key.requestsYUV444) as? Bool ?? true
        vSyncEnabled = defaults.object(forKey: Key.vSyncEnabled) as? Bool ?? false
        audioConfiguration = (defaults.string(forKey: Key.audioConfiguration)
            .flatMap(AudioConfiguration.init(rawValue:))) ?? .stereo
        let stored = defaults.integer(forKey: Key.framesPerSecond)
        storedFramesPerSecond = stored > 0
            ? Self.clamp(stored)
            : Self.clamp(NSScreen.main?.maximumFramesPerSecond ?? 60)
        // Following the display is the default, for fresh installs and
        // upgrades alike: the hand-set number stays stored underneath and
        // comes back exactly as it was when the toggle turns off.
        storedFollowDisplayFrameRate =
            defaults.object(forKey: Key.followDisplayFrameRate) as? Bool ?? true

        let storedWidth = defaults.integer(forKey: Key.width)
        let storedHeight = defaults.integer(forKey: Key.height)
        let hasExplicitSize = storedWidth > 0 && storedHeight > 0
        resolution = hasExplicitSize
            ? StreamResolution(width: storedWidth, height: storedHeight)
            : StreamResolution(width: 1920, height: 1080)
        // A fresh install follows the display. An upgrade that already has an
        // explicit size stored keeps honouring it rather than silently switching
        // the user to the matched size behind their back.
        matchesDisplay = defaults.object(forKey: Key.matchesDisplay) as? Bool ?? !hasExplicitSize
        // `exactly:` because a hand-edited negative or oversized number would
        // otherwise trap at launch. 0 is "the window's display".
        streamDisplayID = CGDirectDisplayID(exactly: defaults.integer(forKey: Key.displayID)) ?? 0
        let hasStoredLocalBitrate = defaults.object(forKey: Key.localBitrate) != nil
        let hasStoredRemoteBitrate = defaults.object(forKey: Key.remoteBitrate) != nil
        let storedLocalPreset = defaults.string(forKey: Key.localQualityPreset)
            .flatMap(QualityPreset.init(rawValue:))
        let storedRemotePreset = defaults.string(forKey: Key.remoteQualityPreset)
            .flatMap(QualityPreset.init(rawValue:))

        // Fresh installs start at Quality on this network and Performance away
        // from home. An upgrade with a saved bitrate keeps that number and is
        // reconciled below when it predates the per-network preset keys.
        storedLocalBitrateKbps = hasStoredLocalBitrate
            ? defaults.integer(forKey: Key.localBitrate)
            : (storedLocalPreset?.configuration ?? QualityPreset.quality.configuration!)
        storedRemoteBitrateKbps = hasStoredRemoteBitrate
            ? defaults.integer(forKey: Key.remoteBitrate)
            : (storedRemotePreset?.configuration ?? QualityPreset.performance.configuration!)
        storedLocalQualityPreset = storedLocalPreset
            ?? (hasStoredLocalBitrate ? .custom : .quality)
        storedRemoteQualityPreset = storedRemotePreset
            ?? (hasStoredRemoteBitrate ? .custom : .performance)
        applyRemoteBitrateOnWifi =
            defaults.object(forKey: Key.applyRemoteBitrateOnWifi) as? Bool ?? false
        if storedLocalPreset == nil && hasStoredLocalBitrate {
            reconcileQualityPreset(for: .local)
        }
        if storedRemotePreset == nil && hasStoredRemoteBitrate {
            reconcileQualityPreset(for: .remote)
        }
    }
}

/// A capture size to ask the host for.
struct StreamResolution: Hashable, Sendable, Identifiable {
    var width: Int
    var height: Int

    var id: String { label }

    var label: String { "\(width) × \(height)" }

    /// The label with whatever this size is commonly called after it, so a menu
    /// of 36 numbers is still readable. Sizes nobody has a name for keep the
    /// numbers alone.
    var menuLabel: String {
        Self.nicknames[self].map { "\(label)  (\($0))" } ?? label
    }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    init(_ resolution: DisplayGeometry.Resolution) {
        self.width = resolution.width
        self.height = resolution.height
    }

    /// The size a stream that follows the display asks for: the most pixels that
    /// display can actually show.
    ///
    /// Two limits, and the smaller wins. The panel's own pixel grid comes from
    /// the display's mode list, and the framebuffer comes from the point size and
    /// the backing scale; see
    /// ``DisplayGeometry/matchedPixels(panelPixels:backingPixels:)``. The launch
    /// mode is not part of it. A windowed stream asks for the same size as a
    /// fullscreen one and scales into whatever window it is given, which is what
    /// following the monitor means.
    static func matched(on screen: NSScreen?) -> StreamResolution {
        guard let screen else { return StreamResolution(width: 1920, height: 1080) }
        let backing = DisplayGeometry.backingPixels(pointSize: screen.frame.size,
                                                    scale: screen.backingScaleFactor)
        return StreamResolution(DisplayGeometry.matchedPixels(panelPixels: screen.panelPixels,
                                                              backingPixels: backing))
    }

    /// One heading in the resolution menu.
    struct Group: Identifiable {
        let name: String
        let sizes: [StreamResolution]

        var id: String { name }
    }

    /// Stream sizes grouped by aspect ratio and sorted by pixel count.
    /// The host can scale to a size other than the display's native resolution.
    static let catalog: [Group] = [
        Group(name: "16:9", sizes: [
            StreamResolution(width: 1280, height: 720),
            StreamResolution(width: 1366, height: 768),
            StreamResolution(width: 1600, height: 900),
            StreamResolution(width: 1920, height: 1080),
            StreamResolution(width: 2560, height: 1440),
            StreamResolution(width: 3200, height: 1800),
            StreamResolution(width: 3840, height: 2160),
            StreamResolution(width: 4096, height: 2304),
            StreamResolution(width: 4480, height: 2520),
            StreamResolution(width: 5120, height: 2880),
            StreamResolution(width: 6016, height: 3384),
            StreamResolution(width: 7680, height: 4320)
        ]),
        Group(name: "16:10", sizes: [
            StreamResolution(width: 1280, height: 800),
            StreamResolution(width: 1440, height: 900),
            StreamResolution(width: 1680, height: 1050),
            StreamResolution(width: 1920, height: 1200),
            StreamResolution(width: 2304, height: 1440),
            StreamResolution(width: 2560, height: 1600),
            StreamResolution(width: 2880, height: 1800),
            StreamResolution(width: 3072, height: 1920),
            StreamResolution(width: 3840, height: 2400)
        ]),
        // The notched panels, which are none of the standard ratios: a 14-inch
        // MacBook Pro is 1.539:1 and nothing else on this list is.
        Group(name: "Mac laptop panels", sizes: [
            StreamResolution(width: 2560, height: 1664),
            StreamResolution(width: 2880, height: 1864),
            StreamResolution(width: 3024, height: 1964),
            StreamResolution(width: 3456, height: 2234)
        ]),
        Group(name: "Ultrawide", sizes: [
            StreamResolution(width: 2560, height: 1080),
            StreamResolution(width: 3840, height: 1080),
            StreamResolution(width: 3440, height: 1440),
            StreamResolution(width: 3840, height: 1600),
            StreamResolution(width: 5120, height: 1440),
            StreamResolution(width: 5120, height: 2160),
            StreamResolution(width: 7680, height: 2160)
        ]),
        Group(name: "4:3, 5:4 and cinema", sizes: [
            StreamResolution(width: 1024, height: 768),
            StreamResolution(width: 1280, height: 1024),
            StreamResolution(width: 1600, height: 1200),
            StreamResolution(width: 4096, height: 2160)
        ])
    ]

    /// Every catalogued size, flat.
    static let common: [StreamResolution] = catalog.flatMap(\.sizes)

    /// What people call these sizes. Kept beside the catalog rather than on the
    /// struct, because the struct is the picker's tag and a size restored from
    /// `UserDefaults` carries width and height and nothing else: a name in the
    /// stored value would make 3840x2160 from disk a different value from
    /// 3840x2160 in the menu, and the menu would show blank while set to it.
    private static let nicknames: [StreamResolution: String] = [
        StreamResolution(width: 1280, height: 720): "720p",
        StreamResolution(width: 1920, height: 1080): "1080p",
        StreamResolution(width: 2560, height: 1440): "1440p",
        StreamResolution(width: 3840, height: 2160): "4K",
        StreamResolution(width: 4096, height: 2304): "iMac 4K",
        StreamResolution(width: 4480, height: 2520): "iMac 24-inch",
        StreamResolution(width: 5120, height: 2880): "5K, Studio Display",
        StreamResolution(width: 6016, height: 3384): "Pro Display XDR",
        StreamResolution(width: 7680, height: 4320): "8K",
        StreamResolution(width: 2304, height: 1440): "MacBook 12-inch",
        StreamResolution(width: 2560, height: 1600): "MacBook Pro 13-inch",
        StreamResolution(width: 2880, height: 1800): "MacBook Pro 15-inch",
        StreamResolution(width: 3072, height: 1920): "MacBook Pro 16-inch, 2019",
        StreamResolution(width: 2560, height: 1664): "MacBook Air 13-inch",
        StreamResolution(width: 2880, height: 1864): "MacBook Air 15-inch",
        StreamResolution(width: 3024, height: 1964): "MacBook Pro 14-inch",
        StreamResolution(width: 3456, height: 2234): "MacBook Pro 16-inch",
        StreamResolution(width: 2560, height: 1080): "21:9",
        StreamResolution(width: 3840, height: 1080): "32:9",
        StreamResolution(width: 3440, height: 1440): "21:9",
        StreamResolution(width: 3840, height: 1600): "24:10",
        StreamResolution(width: 5120, height: 1440): "32:9",
        StreamResolution(width: 5120, height: 2160): "21:9",
        StreamResolution(width: 7680, height: 2160): "32:9",
        StreamResolution(width: 1024, height: 768): "4:3",
        StreamResolution(width: 1280, height: 1024): "5:4",
        StreamResolution(width: 1600, height: 1200): "4:3",
        StreamResolution(width: 4096, height: 2160): "DCI 4K"
    ]
}

extension NSScreen {
    /// The `CGDirectDisplayID` behind this screen, `0` if the device
    /// description does not carry one.
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// The panel's own pixel grid, or nil when this display's mode list says
    /// nothing usable.
    ///
    /// `NSScreen` cannot answer this. Its `frame` times its
    /// `backingScaleFactor` is the framebuffer, which on a scaled Retina mode
    /// is not the panel: a MacBook Air 13" set to "looks like 1470x956" reports
    /// that at 2x, so 2940x1912, while the panel it draws onto is 2560x1664.
    /// The mode list is where the panel size actually lives.
    ///
    /// `kCGDisplayShowDuplicateLowResolutionModes` is asked for because the 1x
    /// twin of each HiDPI mode is hidden by default, and those twins are the
    /// fallback when a display flags nothing as native. Around 30 microseconds
    /// per call on that Mac, so it is read live at every use rather than cached
    /// and left to go stale across a dock or a mode change.
    var panelPixels: DisplayGeometry.Resolution? {
        let id = displayID
        guard id != 0 else { return nil }
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else {
            return nil
        }
        return DisplayGeometry.panelPixels(from: modes.map {
            DisplayGeometry.DisplayMode(pointWidth: $0.width,
                                        pointHeight: $0.height,
                                        pixelWidth: $0.pixelWidth,
                                        pixelHeight: $0.pixelHeight,
                                        isNative: $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0)
        })
    }

    /// A name to show in a picker: the localized display name, falling back to
    /// something rather than an empty row.
    var pickerName: String {
        let name = localizedName
        return name.isEmpty ? "Display \(displayID)" : name
    }
}

/// Video: what the host is asked to send, and how the window opens.
struct VideoSettings: View {
    @Bindable var preferences: StreamPreferences
    /// Whether a stream is on screen. Video settings describe the next stream,
    /// so a change made now takes effect the next time one starts, and the tab
    /// says so rather than pretending it applies live.
    var streamActive = false
    /// `NSScreen` values are live but not observable. One generation at the
    /// page boundary refreshes every display-derived row together: the display
    /// list, matched resolution, refresh rate, warnings, and automatic bitrate.
    @State private var screenGeneration = 0
    /// The same idea for audio devices, which are not observable either. Core
    /// Audio has no notification-centre equivalent, so ``MicrophoneDeviceWatch``
    /// turns its HAL listener into a counter this page can watch.
    @State private var deviceGeneration = 0
    @State private var microphoneWatch: MicrophoneDeviceWatch?

    var body: some View {
        let screens = NSScreen.screens

        Form {
            if streamActive {
                Section {
                    Label("A stream is running. These changes take effect the next time you start a stream.",
                          systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                Picker("Open streams", selection: $preferences.launchMode) {
                    ForEach(StreamLaunchMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.inline)

                if screens.count > 1 {
                    DisplayPicker(preferences: preferences, screens: screens,
                                  screenGeneration: screenGeneration)
                }

                ResolutionPicker(preferences: preferences,
                                 screenGeneration: screenGeneration)

                FrameRatePicker(preferences: preferences,
                                screenGeneration: screenGeneration)

                Toggle("V-Sync", isOn: $preferences.vSyncEnabled)
                note("Waits for this Mac's display before handing over each frame. Turning it off can cut latency, but uneven frame arrival can look less smooth.")

                Picker("Codec", selection: $preferences.codecPreference) {
                    ForEach(CodecPreference.allCases, id: \.self) { codec in
                        Text(codec.label).tag(codec)
                    }
                }
                .pickerStyle(.inline)
                note("Automatic chooses the newest option available for your hardware.")

                Picker("HDR", selection: $preferences.hdrMode) {
                    ForEach(HDRMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                note("Streaming in HDR requires 10-bit color support. This is automatic with a virtual display.")

                Toggle("Caracal Color", isOn: $preferences.caracalColor)
                note(StreamSettingsCopy.caracalColor)

                Toggle("4:4:4 Color", isOn: $preferences.requestsYUV444)
                note("Color like you've seen it before.")
            } header: {
                Text("Display")
            }

            Section {
                BitratePicker(preferences: preferences, scope: .local,
                              screenGeneration: screenGeneration)
                BitratePicker(preferences: preferences, scope: .remote,
                              screenGeneration: screenGeneration)
            } header: {
                Text("Network")
            } footer: {
                note("Set maximum bitrate negotiation per network configuration.")
            }

            Section {
                Picker("Audio", selection: $preferences.audioConfiguration) {
                    ForEach(AudioConfiguration.allCases, id: \.self) { configuration in
                        Text(configuration.label).tag(configuration)
                    }
                }
                .pickerStyle(.inline)
                note("Uses the Steam streaming speakers to route the PC's audio through Caracal.")

                MicrophonePicker(preferences: preferences,
                                 devices: MicrophoneDevices.available(),
                                 deviceGeneration: deviceGeneration)
                note(StreamSettingsCopy.caracalMic)

                Toggle("Xbox 360 Mode", isOn: $preferences.xboxThreeSixtyVoice)
                    .onChange(of: preferences.xboxThreeSixtyVoice) { _, enabled in
                        AppModel.live?.activeStream?.setXboxThreeSixtyVoiceEnabled(enabled)
                    }
                note("Applies a classic Xbox 360 party chat voice effect to your outgoing microphone.")
            } header: {
                Text("Audio")
            }

            Section {
                Toggle("Stats Overlay", isOn: $preferences.showStatistics)

                Toggle("Advanced profiling", isOn: $preferences.advancedProfiling)

                Button("Open Logs Folder") {
                    NSWorkspace.shared.open(ServalLog.directory)
                }
            } header: {
                Text("Diagnostics")
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screenGeneration += 1
        }
        .onAppear {
            // Held in state so the listener is removed when the page goes away.
            // The handler is delivered on the main queue, never an audio thread.
            microphoneWatch = MicrophoneDeviceWatch {
                MainActor.assumeIsolated { deviceGeneration += 1 }
            }
        }
        .onDisappear { microphoneWatch = nil }
    }

    /// A caption row under a control, or a section footer. One place for the
    /// styling so the notes read the same everywhere.
    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Frame rate as a slider that snaps to the rates people actually use, beside
/// a field for everything else.
///
/// The slider is indexed over the common rates rather than run over a
/// continuous range, which is what makes it land exactly on 60 or 144 instead
/// of near them. A rate typed into the field that is not one of those keeps the
/// slider at the closest one, so the control never disagrees with the value.
struct FrameRatePicker: View {
    @Bindable var preferences: StreamPreferences
    /// Changes whenever AppKit reports a display reconfiguration. Passed from
    /// `VideoSettings` so every display-derived row refreshes in one pass.
    let screenGeneration: Int

    private var rates: [Int] { StreamPreferences.commonFrameRates }

    /// Index of the rate nearest `rate`, so a typed value that is not one of
    /// the common ones still puts the slider somewhere sensible.
    private func index(for rate: Int) -> Double {
        let nearest = rates.enumerated().min {
            abs($0.element - rate) < abs($1.element - rate)
        }
        return Double(nearest?.offset ?? 0)
    }

    var body: some View {
        // Read the values here, in `body` itself.
        //
        // This line is load-bearing. Observation registers a dependency only
        // for properties read while the body runs, and a `Binding`'s getter
        // runs later. Without this read nothing re-renders when the rate
        // changes, and the text field is never told to update: the slider moves
        // and the number sits still.
        let current = preferences.framesPerSecond
        let displayRate = preferences.displayFrameRate
        _ = screenGeneration

        // Two rows, so the slider gets the whole width instead of whatever is
        // left after a label, a field and a unit have taken theirs.
        return VStack(alignment: .leading, spacing: 8) {
            // Named for what it follows, not just "Follow my display": the
            // resolution row directly above has a follow-the-display entry of
            // its own, and two controls a line apart saying the same four words
            // about two different things is a coin toss for the reader.
            Toggle("Follow my display's refresh rate", isOn: $preferences.followDisplayFrameRate)

            if preferences.followDisplayFrameRate {
                Text("\(displayRate) fps · \(preferences.targetScreen?.pickerName ?? "display")")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    Text("Frame rate")
                    Spacer()
                    NumberField(value: $preferences.framesPerSecond,
                                display: current,
                                range: StreamPreferences.frameRateRange)
                        .frame(width: 62)
                    Text("fps")
                        .foregroundStyle(.secondary)
                }
                // The end labels belong to the slider, so AppKit places them
                // against the real track rather than at a padding guessed by eye.
                Slider(value: Binding(get: { index(for: current) },
                                      set: { preferences.framesPerSecond = rates[Int($0.rounded())] }),
                       in: 0...Double(rates.count - 1), step: 1) {
                    EmptyView()
                } minimumValueLabel: {
                    Text("\(rates.first ?? 30)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } maximumValueLabel: {
                    Text("\(rates.last ?? 240)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                if current > displayRate {
                    Label {
                        Text("This display tops out at \(displayRate) Hz. Asking for \(current) fps makes the host encode frames the screen can't show: every frame gets fewer bits, and the extras add delay, not smoothness.")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .foregroundStyle(.orange)
                }
            }
        }
    }
}

/// Which display a fullscreen stream opens on, and whose size a matched stream
/// follows. Only shown when more than one screen is attached.
struct DisplayPicker: View {
    @Bindable var preferences: StreamPreferences
    let screens: [NSScreen]
    let screenGeneration: Int

    /// Mirrors `targetScreen`'s fallback without throwing away the stored
    /// display ID. An unplugged target reads as Window's display now, then
    /// returns to its saved display if that screen is connected again.
    private var selection: Binding<CGDirectDisplayID> {
        Binding(
            get: {
                let stored = preferences.streamDisplayID
                return stored == 0 || screens.contains(where: { $0.displayID == stored })
                    ? stored : 0
            },
            set: { preferences.streamDisplayID = $0 })
    }

    var body: some View {
        _ = screenGeneration
        return Picker("Display", selection: selection) {
            Text("Window's display").tag(CGDirectDisplayID(0))
            ForEach(screens, id: \.displayID) { screen in
                Text(screen.pickerName).tag(screen.displayID)
            }
        }
    }
}

/// Which microphone Caracal Chat sends, with a follow-the-system entry at the
/// top.
///
/// Built the same way as ``DisplayPicker`` and for the same reason: a USB
/// interface that is unplugged should read as System default now and come back
/// to the stored choice when it is plugged in again, rather than having the
/// preference quietly rewritten to whatever else was attached at the time.
struct MicrophonePicker: View {
    @Bindable var preferences: StreamPreferences
    let devices: [MicrophoneDevice]
    /// Bumped whenever Core Audio reports a device change, so the list and the
    /// selection re-read. The audio equivalent of `screenGeneration`.
    let deviceGeneration: Int

    /// The empty string stands for "follow the system default", because
    /// `Picker` cannot tag an optional cleanly.
    private var selection: Binding<String> {
        Binding(
            get: {
                guard let stored = preferences.micDeviceUID else { return "" }
                return devices.contains(where: { $0.uid == stored }) ? stored : ""
            },
            set: { preferences.micDeviceUID = $0.isEmpty ? nil : $0 })
    }

    var body: some View {
        _ = deviceGeneration
        return Picker("Microphone", selection: selection) {
            Text("System default").tag("")
            ForEach(devices) { device in
                Text(device.name).tag(device.uid)
            }
        }
    }
}

/// The first menu item shows the current display's resolution.
/// The remaining sizes are grouped by aspect ratio.
struct ResolutionPicker: View {
    @Bindable var preferences: StreamPreferences
    /// Changes whenever AppKit reports a display reconfiguration. Passed from
    /// `VideoSettings` so the matched label moves with the rest of the page.
    let screenGeneration: Int

    /// The picker's selection: either follow the display or a fixed size.
    private enum Choice: Hashable {
        case match
        case fixed(StreamResolution)
    }

    private var selection: Binding<Choice> {
        Binding(
            get: { preferences.matchesDisplay ? .match : .fixed(preferences.resolution) },
            set: { choice in
                switch choice {
                case .match:
                    preferences.matchesDisplay = true
                case .fixed(let size):
                    preferences.matchesDisplay = false
                    preferences.resolution = size
                }
            })
    }

    /// A size set by URL, Shortcuts, or an older build that is not in the
    /// catalog. It still needs a row, or the menu shows blank while set to it.
    private var uncatalogued: StreamResolution? {
        guard !preferences.matchesDisplay,
              !StreamResolution.common.contains(preferences.resolution) else { return nil }
        return preferences.resolution
    }

    var body: some View {
        // Read these here, in `body` itself. Observation registers a dependency
        // only for what the body reads, and a value read solely inside the
        // Binding's getter never triggers a redraw.
        let matched = StreamResolution.matched(on: preferences.targetScreen)
        _ = screenGeneration

        return Picker("Resolution", selection: selection) {
            Text("Follow my display  (\(matched.label))")
                .tag(Choice.match)
            if let uncatalogued {
                Text(uncatalogued.label).tag(Choice.fixed(uncatalogued))
            }
            ForEach(StreamResolution.catalog) { group in
                Section(group.name) {
                    ForEach(group.sizes) { size in
                        Text(size.menuLabel).tag(Choice.fixed(size))
                    }
                }
            }
        }
    }
}

/// A plain `NSTextField` for a whole number.
///
/// SwiftUI's `TextField` inside a `Form` fought this in two ways worth
/// recording: the form made it first responder as soon as Settings opened, so
/// it came up selected, and a value binding rewrote the text under the cursor
/// while it was being typed. Dropping to AppKit means commit happens exactly
/// when the user says so, on Return or on leaving the field, and never in the
/// middle of a number.
/// Preset and custom bitrate field for one scope, LAN or internet.
struct BitratePicker: View {
    @Bindable var preferences: StreamPreferences
    let scope: NetworkScope
    /// Automatic bitrate follows the live matched size and refresh rate.
    let screenGeneration: Int

    private var label: String {
        switch scope {
        case .local: "On this network"
        case .remote: "Away from home"
        }
    }

    /// Automatic is a bitrate mode, not a custom preset. Keeping it in this
    /// picker's selection stops a clean automatic value from presenting as a
    /// selected Custom segment with a calculated number in an editable field.
    private enum Choice: CaseIterable, Identifiable {
        case automatic
        case quality
        case balanced
        case performance
        case custom

        var id: Self { self }

        var label: String {
            switch self {
            case .automatic: "Auto"
            case .quality: "Quality"
            case .balanced: "Balanced"
            case .performance: "Performance"
            case .custom: "Custom"
            }
        }

        init(preset: QualityPreset) {
            switch preset {
            case .quality: self = .quality
            case .balanced: self = .balanced
            case .performance: self = .performance
            case .custom: self = .custom
            }
        }

        var preset: QualityPreset? {
            switch self {
            case .automatic: nil
            case .quality: .quality
            case .balanced: .balanced
            case .performance: .performance
            case .custom: .custom
            }
        }
    }

    /// The field works in whole Mbps; everything stored and sent is kbps.
    /// Converting in one place keeps the rounding from drifting.
    private var megabits: Binding<Int> {
        Binding(get: { max(1, (preferences.bitrateKbps(for: scope) + 500) / 1000) },
                set: { set(kbps: $0 * 1000) })
    }

    private func set(kbps: Int) {
        switch scope {
        case .local: preferences.localBitrateKbps = kbps
        case .remote: preferences.remoteBitrateKbps = kbps
        }
    }

    private var choice: Choice {
        preferences.bitrateIsAutomatic(for: scope)
            ? .automatic
            : Choice(preset: preferences.qualityPreset(for: scope))
    }

    /// Picking Custom while Auto is active freezes the number currently shown,
    /// rounded to the whole Mbps the field edits. Every other choice maps
    /// directly to its stored mode or preset.
    private var choiceSelection: Binding<Choice> {
        Binding(get: { choice }, set: { selected in
            if selected == .automatic {
                preferences.useRecommendedBitrate(for: scope)
                return
            }
            guard let preset = selected.preset else { return }
            if preset == .custom, preferences.bitrateIsAutomatic(for: scope) {
                let current = preferences.bitrateKbps(for: scope)
                set(kbps: max(1, (current + 500) / 1000) * 1000)
            }
            preferences.setQualityPreset(preset, scope: scope)
        })
    }

    var body: some View {
        // Read the value here, in `body` itself. Observation registers a
        // dependency only for properties read while the body runs, so a value
        // read solely inside a Binding's getter never triggers a redraw and the
        // field sits still while another control moves the bitrate.
        let current = preferences.bitrateKbps(for: scope)
        let selected = choice
        _ = screenGeneration

        return VStack(alignment: .leading, spacing: 8) {
            Text(label)
            Picker("", selection: choiceSelection) {
                ForEach(Choice.allCases) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch selected {
            case .automatic:
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Calculated from \(preferences.captureResolution.label) at \(preferences.effectiveFramesPerSecond) fps")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 10)
                    Text("\(max(1, (current + 500) / 1000)) Mbps")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            case .custom:
                HStack(spacing: 8) {
                    Text("Custom bitrate")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    NumberField(value: megabits,
                                display: max(1, (current + 500) / 1000),
                                range: 1...(StreamPreferences.bitrateRange.upperBound / 1000))
                        .frame(width: 62)
                    Text("Mbps")
                        .foregroundStyle(.secondary)
                }
            case .quality, .balanced, .performance:
                HStack(spacing: 10) {
                    Text("Fixed bitrate")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(max(1, (current + 500) / 1000)) Mbps")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            if scope == .remote {
                Toggle("Apply to all wireless connections",
                       isOn: $preferences.applyRemoteBitrateOnWifi)
                    .toggleStyle(.checkbox)
            }
        }
        .padding(.vertical, 2)
    }
}

struct NumberField: NSViewRepresentable {
    @Binding var value: Int
    /// The value to show. Passed separately so the field redraws whenever the
    /// enclosing view read the value, rather than only when the binding's
    /// identity happens to change.
    let display: Int
    let range: ClosedRange<Int>

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.alignment = .right
        field.isBordered = true
        field.bezelStyle = .roundedBezel
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.commit(_:))
        field.stringValue = String(display)
        // Settings should not open with this field selected and its contents
        // highlighted, which is what the form does on its own.
        DispatchQueue.main.async { [weak field] in
            guard let field, field.window?.firstResponder === field.currentEditor() else { return }
            field.window?.makeFirstResponder(nil)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.value = $value
        context.coordinator.range = range

        // Rewrite unless the user is part-way through typing a number.
        //
        // Being focused is not enough to skip on. The settings form focuses
        // this field the moment the window opens, so it has a field editor from
        // the start, and skipping whenever there is one would block every
        // update for the life of the window: the slider moves, the value
        // changes, and the number never budges. Focus is not editing; typing
        // is.
        guard !context.coordinator.isTyping else { return }
        let text = String(display)
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(value: $value, range: range)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var value: Binding<Int>
        var range: ClosedRange<Int>
        /// True only between the first keystroke and the end of editing, so a
        /// field that merely holds focus still follows the slider.
        private(set) var isTyping = false

        init(value: Binding<Int>, range: ClosedRange<Int>) {
            self.value = value
            self.range = range
        }

        /// Return, or the field losing focus.
        @objc func commit(_ sender: NSTextField) {
            isTyping = false
            apply(sender)
        }

        func controlTextDidChange(_ notification: Notification) {
            isTyping = true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            isTyping = false
            guard let field = notification.object as? NSTextField else { return }
            apply(field)
        }

        private func apply(_ field: NSTextField) {
            let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
            if let number = Int(typed) {
                value.wrappedValue = min(max(number, range.lowerBound), range.upperBound)
            }
            // Whatever was typed, the field ends up showing the value that was
            // actually stored, so a rejected or clamped entry is visible
            // rather than silently ignored.
            field.stringValue = String(value.wrappedValue)
        }
    }
}

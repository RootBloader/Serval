import Foundation
import Testing
@testable import MoonlightCore

/// A `/launch` missing any required parameter comes back as
/// `400 Missing launch parameter`, and the reply names no field, so a gap here
/// is invisible until a real host refuses it. Found exactly that way against
/// a real Sunshine host.
@Suite struct LaunchRequestTests {
    private static let key = RemoteInputKey(
        key: Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
                   0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]),
        keyID: 0x0102_0304)

    private static func request(
        settings: StreamSettings = StreamSettings(),
        optimize: Bool = false,
        audioOnHost: Bool = false
    ) -> LaunchRequest {
        LaunchRequest(settings: settings, remoteInputKey: key,
                      optimizeGameSettings: optimize, playAudioOnHost: audioOnHost)
    }

    private static func values(_ items: [URLQueryItem]) -> [String: String] {
        Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } },
                   uniquingKeysWith: { first, _ in first })
    }

    /// The set both host families require. Losing any one is a 400.
    @Test func launchCarriesEveryParameterAHostRequires() {
        let items = Self.request().queryItems
        let sent = Self.values(items)

        for name in ["mode", "additionalStates", "sops",
                     "rikey", "rikeyid", "localAudioPlayMode", "surroundAudioInfo",
                     "remoteControllersBitmap", "gcmap", "gcpersist"] {
            #expect(sent[name] != nil, "missing \(name)")
        }
        #expect(sent["additionalStates"] == "1")
        // No item may be empty either: a present-but-blank value reads to a
        // host the same as an absent one.
        #expect(items.allSatisfy { ($0.value?.isEmpty == false) })
    }

    @Test func modeIsWidthByHeightByFrameRate() {
        #expect(Self.request().mode == "1920x1080x60")
        let uhd = StreamSettings(width: 3840, height: 2160, fps: 120)
        #expect(Self.request(settings: uhd).mode == "3840x2160x120")
        #expect(Self.values(Self.request(settings: uhd).queryItems)["mode"] == "3840x2160x120")
    }

    /// Neither of these should be on unless asked for: one changes the host's
    /// desktop resolution, the other plays game audio into an empty room.
    @Test func hostSideBehaviourIsOffUnlessRequested() {
        let sent = Self.values(Self.request().queryItems)
        #expect(sent["sops"] == "0")
        #expect(sent["localAudioPlayMode"] == "0")

        let opted = Self.values(Self.request(optimize: true, audioOnHost: true).queryItems)
        #expect(opted["sops"] == "1")
        #expect(opted["localAudioPlayMode"] == "1")
    }

    /// The launch query and the config the core is handed have to agree, or
    /// input and audio decrypt to noise on a stream that otherwise connects.
    @Test func theKeyInTheQueryIsTheKeyTheCoreIsGiven() {
        let request = Self.request()
        let sent = Self.values(request.queryItems)
        #expect(sent["rikey"] == "00112233445566778899aabbccddeeff")
        #expect(sent["rikeyid"] == "16909060")

        var configuration = request.settings.streamConfiguration(remoteInputKey: request.remoteInputKey)
        let configKey = withUnsafeBytes(of: &configuration.remoteInputAesKey) { Array($0) }
        #expect(configKey == Array(Self.key.key))
    }

    @Test func hdrCapabilitySetFollowsTheSettingsOnLaunchAndResume() {
        let sdr = Self.values(Self.request().queryItems)
        #expect(sdr["hdrMode"] == nil)
        #expect(sdr["clientHdrCapVersion"] == nil)

        let hdr = StreamSettings(requestsHDR: true)
        let launch = Self.values(Self.request(settings: hdr).queryItems)
        let resume = Self.values(Self.request(settings: hdr).resumeQueryItems)
        for name in ["hdrMode", "clientHdrCapVersion", "clientHdrCapSupportedFlagsInUint32",
                     "clientHdrCapMetaDataId", "clientHdrCapDisplayData"] {
            #expect(launch[name] != nil)
            #expect(resume[name] == launch[name])
        }
    }

    @Test func surroundAudioInfoMatchesTheNegotiatedLayout() {
        let stereo = Self.values(Self.request().queryItems)
        #expect(stereo["surroundAudioInfo"] == String(AudioConfiguration.stereo.surroundAudioInfo))

        let settings = StreamSettings(audioConfiguration: .surround51)
        let surround = Self.values(Self.request(settings: settings).queryItems)
        #expect(surround["surroundAudioInfo"] == String(AudioConfiguration.surround51.surroundAudioInfo))
        #expect(stereo["surroundAudioInfo"] != surround["surroundAudioInfo"])

        // 7.1 too, and the resume query carries the same value as launch: a
        // resumed session that dropped the surround field would renegotiate
        // audio to the core's default.
        let eight = StreamSettings(audioConfiguration: .surround71)
        let request = Self.request(settings: eight)
        #expect(Self.values(request.queryItems)["surroundAudioInfo"]
            == String(AudioConfiguration.surround71.surroundAudioInfo))
        #expect(Self.values(request.resumeQueryItems)["surroundAudioInfo"]
            == String(AudioConfiguration.surround71.surroundAudioInfo))
    }

    /// The core generates parameters of its own that enable features it then
    /// expects to have; dropping them silently gives those up.
    @Test func theCoresOwnParametersRideAlong() {
        let core = StreamSession.coreLaunchQueryItems
        let sent = Self.values(Self.request().queryItems)
        for item in core {
            #expect(sent[item.name] != nil, "core parameter \(item.name) was dropped")
        }
        #expect(Self.values(Self.request().resumeQueryItems).count >= core.count + 3)
    }

    @Test func resumeMatchesMoonlightQtLaunchParameters() {
        let request = Self.request()
        let sent = Self.values(Self.request().resumeQueryItems)
        #expect(sent["rikey"] != nil)
        #expect(sent["rikeyid"] != nil)
        #expect(sent == Self.values(request.queryItems))
    }

    // MARK: - Caracal Color

    /// The value the client resolved reaches the host, and only then.
    @Test func caracalColorSendsItsWhiteLevelWhenThereIsOne() {
        let hdr = StreamSettings(requestsHDR: true)
        let with = LaunchRequest(settings: hdr, remoteInputKey: Self.key,
                                 sdrWhiteLevelNits: 200)
        #expect(Self.values(with.queryItems)["caracalSdrWhiteNits"] == "200")

        // nil means the switch is off or the stream is SDR. The item must then
        // be absent rather than zero, which a host would read as a level to set.
        let without = LaunchRequest(settings: hdr, remoteInputKey: Self.key,
                                    sdrWhiteLevelNits: nil)
        #expect(Self.values(without.queryItems)["caracalSdrWhiteNits"] == nil)
    }

    /// Windows only has an SDR white level while it is in HDR mode, so an SDR
    /// stream must not carry one even if a level was resolved. The HDR block
    /// is where it rides, so this is structural rather than a second guard.
    @Test func anSdrStreamCarriesNoWhiteLevel() {
        let sdr = StreamSettings(requestsHDR: false)
        let request = LaunchRequest(settings: sdr, remoteInputKey: Self.key,
                                    sdrWhiteLevelNits: 200)
        #expect(Self.values(request.queryItems)["caracalSdrWhiteNits"] == nil)
        #expect(Self.values(request.queryItems)["hdrMode"] == nil)
    }

    /// The peak rides with HDR like the white level, and an unknown one is left
    /// out so the host keeps its own default.
    @Test func theDisplaysPeakIsSentOnlyWhenKnownAndOnlyForHDR() {
        func peak(hdr: Bool, _ nits: Int?) -> String? {
            Self.values(LaunchRequest(settings: StreamSettings(requestsHDR: hdr), remoteInputKey: Self.key,
                                      hdrPeakNits: nits).queryItems)["caracalHdrPeakNits"]
        }
        #expect(peak(hdr: true, 729) == "729")
        #expect(peak(hdr: true, nil) == nil)
        #expect(peak(hdr: false, 729) == nil)
    }

    /// Sending it must not disturb what hosts already require, since a launch
    /// missing any required field fails as an unnamed 400.
    @Test func theWhiteLevelDoesNotDisplaceAnyRequiredParameter() {
        let hdr = StreamSettings(requestsHDR: true)
        let plain = Self.values(LaunchRequest(settings: hdr, remoteInputKey: Self.key).queryItems)
        let carrying = Self.values(LaunchRequest(settings: hdr, remoteInputKey: Self.key,
                                                 sdrWhiteLevelNits: 200).queryItems)
        for (name, value) in plain {
            #expect(carrying[name] == value, "\(name) changed")
        }
        #expect(carrying.count == plain.count + 1)
    }
}

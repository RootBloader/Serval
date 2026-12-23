import CMoonlight
import Foundation
import Testing
@testable import MoonlightCore

// Nothing in this file starts a connection or touches the network. It pins the
// translation layer: the C struct the core is handed, and the query parameters
// the host is handed, which have to agree with each other.

private func bytes(of key: STREAM_CONFIGURATION) -> (key: [UInt8], iv: [UInt8]) {
    var configuration = key
    let keyBytes = withUnsafeBytes(of: &configuration.remoteInputAesKey) { Array($0) }
    let ivBytes = withUnsafeBytes(of: &configuration.remoteInputAesIv) { Array($0) }
    return (keyBytes, ivBytes)
}

private let fixedKey = RemoteInputKey(
    key: Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
               0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]),
    keyID: 0x0102_0304)

@Suite struct StreamSettingsTests {
    @Test func defaultsAre1080p60() {
        let settings = StreamSettings()
        #expect(settings.width == 1920)
        #expect(settings.height == 1080)
        #expect(settings.fps == 60)
        #expect(settings.bitrateKbps == 20_000)
        #expect(settings.packetSize == 1392)
        #expect(settings.audioConfiguration == .stereo)
        #expect(settings.supportedVideoFormats == .h264)
        #expect(settings.clientRefreshRateX100 == 0)
        #expect(settings.streamingRemotely == .auto)
        #expect(settings.encryptionFlags == .all)
        #expect(settings.vSyncEnabled == false)
    }

    @Test func everyFieldReachesTheStreamConfiguration() {
        let settings = StreamSettings(width: 1920,
                                      height: 1080,
                                      fps: 60,
                                      bitrateKbps: 20_000,
                                      packetSize: 1392,
                                      audioConfiguration: .stereo,
                                      supportedVideoFormats: .h264,
                                      clientRefreshRateX100: 5994,
                                      streamingRemotely: .auto,
                                      encryptionFlags: .all)
        let configuration = settings.streamConfiguration(remoteInputKey: fixedKey)

        #expect(configuration.width == 1920)
        #expect(configuration.height == 1080)
        #expect(configuration.fps == 60)
        #expect(configuration.bitrate == 20_000)
        #expect(configuration.packetSize == 1392)
        #expect(configuration.streamingRemotely == STREAM_CFG_AUTO)
        // MAKE_AUDIO_CONFIGURATION(2, 0x3), reproduced in Swift because the
        // macro is function-like and does not import.
        #expect(configuration.audioConfiguration == 0x0003_02CA)
        #expect(configuration.supportedVideoFormats == VIDEO_FORMAT_H264)
        #expect(configuration.clientRefreshRateX100 == 5994)
        // 1080p SDR is Rec.709 limited, not the old placeholder Rec.601.
        #expect(configuration.colorSpace == COLORSPACE_REC_709)
        #expect(configuration.colorRange == COLOR_RANGE_LIMITED)
        #expect(configuration.encryptionFlags == Int32(bitPattern: ENCFLG_ALL))
    }

    @Test func colorSpaceFollowsResolutionAndHDR() {
        // Below 720p SDR is Rec.601.
        let sd = StreamSettings(width: 640, height: 480)
            .streamConfiguration(remoteInputKey: fixedKey)
        #expect(sd.colorSpace == COLORSPACE_REC_601)

        // HD SDR is Rec.709.
        let hd = StreamSettings(width: 1920, height: 1080)
            .streamConfiguration(remoteInputKey: fixedKey)
        #expect(hd.colorSpace == COLORSPACE_REC_709)

        // An HDR request is Rec.2020 regardless of resolution, still limited
        // range: HDR-ness rides the 10-bit format and the per-frame flag.
        let hdr = StreamSettings(width: 3840, height: 2160,
                                 supportedVideoFormats: [.h265, .h265Main10],
                                 requestsHDR: true)
            .streamConfiguration(remoteInputKey: fixedKey)
        #expect(hdr.colorSpace == COLORSPACE_REC_2020)
        #expect(hdr.colorRange == COLOR_RANGE_LIMITED)
    }

    @Test func fourKSixtyShape() {
        let settings = StreamSettings(width: 3840,
                                      height: 2160,
                                      fps: 60,
                                      bitrateKbps: 80_000,
                                      packetSize: 1024,
                                      audioConfiguration: .surround71,
                                      supportedVideoFormats: [.h265, .h265Main10],
                                      clientRefreshRateX100: 12_000,
                                      streamingRemotely: .remote,
                                      encryptionFlags: [.audio, .video])
        let configuration = settings.streamConfiguration(remoteInputKey: fixedKey)

        #expect(configuration.width == 3840)
        #expect(configuration.height == 2160)
        #expect(configuration.fps == 60)
        #expect(configuration.bitrate == 80_000)
        #expect(configuration.packetSize == 1024)
        #expect(configuration.streamingRemotely == STREAM_CFG_REMOTE)
        // MAKE_AUDIO_CONFIGURATION(8, 0x63F)
        #expect(configuration.audioConfiguration == 0x063F_08CA)
        #expect(configuration.supportedVideoFormats == VIDEO_FORMAT_H265 | VIDEO_FORMAT_H265_MAIN10)
        #expect(configuration.clientRefreshRateX100 == 12_000)
        #expect(configuration.encryptionFlags == ENCFLG_AUDIO | ENCFLG_VIDEO)
    }

    @Test func surroundConfigurationsMatchTheHeaderMacros() {
        // MAKE_AUDIO_CONFIGURATION(6, 0x3F)
        #expect(AudioConfiguration.surround51.rawConfiguration == 0x003F_06CA)
        #expect(AudioConfiguration.stereo.channelCount == 2)
        #expect(AudioConfiguration.surround51.channelCount == 6)
        #expect(AudioConfiguration.surround71.channelCount == 8)
        // The Windows channel masks: stereo front L/R, 5.1 adds centre/LFE/back,
        // 7.1 adds side L/R (0x200 | 0x400), which is why it is 0x63F not 0xFF.
        #expect(AudioConfiguration.stereo.channelMask == 0x3)
        #expect(AudioConfiguration.surround51.channelMask == 0x3F)
        #expect(AudioConfiguration.surround71.channelMask == 0x63F)
        // SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION, the /launch parameter.
        #expect(AudioConfiguration.stereo.surroundAudioInfo == 0x0003_0002)
        #expect(AudioConfiguration.surround51.surroundAudioInfo == 0x003F_0006)
        #expect(AudioConfiguration.surround71.surroundAudioInfo == 0x063F_0008)
        // The core validates the magic byte before it will start.
        for configuration in [AudioConfiguration.stereo, .surround51, .surround71] {
            #expect(configuration.rawConfiguration & 0xFF == 0xCA)
            #expect(AudioConfiguration(rawConfiguration: configuration.rawConfiguration) == configuration)
        }
        #expect(AudioConfiguration(rawConfiguration: 0) == nil)
    }

    @Test func settingsTheCoreWouldRejectAreRefusedFirst() {
        func problem(_ settings: StreamSettings) -> String? {
            do {
                try settings.validate()
                return nil
            } catch let error as SessionError {
                guard case .invalidSettings(let message) = error else { return nil }
                return message
            } catch {
                return nil
            }
        }
        #expect(problem(StreamSettings()) == nil)
        #expect(problem(StreamSettings(width: 0)) != nil)
        #expect(problem(StreamSettings(fps: 0)) != nil)
        #expect(problem(StreamSettings(bitrateKbps: 0)) != nil)
        // The core rounds the packet size down to a multiple of 16 and refuses
        // a result of zero.
        #expect(problem(StreamSettings(packetSize: 15)) != nil)
        #expect(problem(StreamSettings(supportedVideoFormats: [])) != nil)
        #expect(problem(StreamSettings(width: 10_000)) != nil)
        // The dimension ceiling is exactly the shared bound, inclusive.
        #expect(problem(StreamSettings(width: StreamLimits.maximumDimension,
                                       height: StreamLimits.maximumDimension)) == nil)
        #expect(problem(StreamSettings(width: StreamLimits.maximumDimension + 1)) != nil)
    }

    /// The shared bounds are what the preferences UI and the intents were
    /// built around; moving one is a decision, not a drive-by, so a change
    /// here must fail a test rather than silently move the app.
    @Test func sharedLimitsHoldTheirAgreedValues() {
        #expect(StreamLimits.maximumDimension == 8192)
        #expect(StreamLimits.frameRateRange == 20...480)
        #expect(StreamLimits.bitrateRangeKbps == 500...500_000)
    }
}

@Suite struct RemoteInputKeyTests {
    @Test func randomKeysAreSixteenBytes() {
        for _ in 0..<16 {
            let key = RemoteInputKey.random()
            #expect(key.key.count == 16)
            #expect(key.keyID >= 0)
        }
        #expect(RemoteInputKey.random().key != RemoteInputKey.random().key)
    }

    @Test func launchQueryCarriesHexKeyAndDecimalIdentifier() {
        let items = fixedKey.launchQueryItems
        #expect(items.count == 2)
        #expect(items[0].name == "rikey")
        #expect(items[0].value == "00112233445566778899aabbccddeeff")
        #expect(items[1].name == "rikeyid")
        #expect(items[1].value == "16909060")  // 0x01020304
    }

    @Test func theSameBytesReachTheStreamConfiguration() {
        let configuration = StreamSettings().streamConfiguration(remoteInputKey: fixedKey)
        let (key, iv) = bytes(of: configuration)

        #expect(key == Array(fixedKey.key))
        // The IV is the key ID big-endian in the first four bytes, zero after.
        // AudioStream.c reads those four back with BE32().
        #expect(iv == [0x01, 0x02, 0x03, 0x04] + [UInt8](repeating: 0, count: 12))
    }

    @Test func randomKeysRoundTripThroughHexIntoTheConfiguration() {
        let key = RemoteInputKey.random()
        let configuration = StreamSettings().streamConfiguration(remoteInputKey: key)
        let (configured, iv) = bytes(of: configuration)

        let hex = key.launchQueryItems.first { $0.name == "rikey" }?.value
        #expect(PairingCrypto.hexDecode(hex ?? "") == Data(configured))

        let identifier = key.launchQueryItems.first { $0.name == "rikeyid" }?.value
        #expect(Int32(identifier ?? "") == key.keyID)
        #expect(Array(iv.prefix(4)) == withUnsafeBytes(of: key.keyID.bigEndian) { Array($0) })
    }

    @Test func aKeyOfTheWrongLengthIsRefused() {
        #expect(throws: SessionError.self) {
            try RemoteInputKey(key: Data(repeating: 0, count: 15), keyID: 1).validate()
        }
        #expect(throws: Never.self) {
            try RemoteInputKey(key: Data(repeating: 0, count: 16), keyID: 1).validate()
        }
    }
}

@Suite struct VideoFormatTests {
    @Test func rawValuesMatchTheHeader() {
        #expect(VideoFormat.h264.rawValue == VIDEO_FORMAT_H264)
        #expect(VideoFormat.h265.rawValue == VIDEO_FORMAT_H265)
        #expect(VideoFormat.h265Main10.rawValue == VIDEO_FORMAT_H265_MAIN10)
        #expect(VideoFormat.anyH265.rawValue == VIDEO_FORMAT_MASK_H265)
        #expect(VideoFormat.any10Bit.contains(.h265Main10))
        #expect(!VideoFormat.any10Bit.contains(.h265))
    }

    @Test func hostWithNoAdvertisedCodecs() {
        // The core refuses to start with serverCodecModeSupport of 0, so an
        // empty answer is the honest one rather than an assumed H.264.
        #expect(VideoFormat.supportedByHost(serverCodecModeSupport: 0) == [])
    }

    @Test func h264OnlyHost() {
        let formats = VideoFormat.supportedByHost(serverCodecModeSupport: Int(SCM_H264))
        #expect(formats == .h264)
        #expect(!formats.contains(.h265))
    }

    @Test func sunshineHostAdvertisingHevcMain10() {
        // A Sunshine host that can do H.264, HEVC, HEVC Main10 and AV1 Main8.
        let advertised = Int(SCM_H264 | SCM_HEVC | SCM_HEVC_MAIN10 | SCM_AV1_MAIN8)
        let formats = VideoFormat.supportedByHost(serverCodecModeSupport: advertised)

        #expect(formats.contains(.h264))
        #expect(formats.contains(.h265))
        #expect(formats.contains(.h265Main10))
        #expect(formats.contains(.av1Main8))
        #expect(!formats.contains(.av1Main10))
        #expect(!formats.contains(.h265Rext8_444))
        #expect(formats.rawValue
            == VIDEO_FORMAT_H264 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H265_MAIN10 | VIDEO_FORMAT_AV1_MAIN8)
    }

    @Test func the444ExtensionsUseADifferentNumberingFromTheFormatBits() {
        // SCM_HEVC_REXT8_444 is 0x00080000 while the format bit for the same
        // profile is 0x0400: the two namespaces are unrelated, which is the
        // whole reason supportedByHost is a table and not a mask.
        let formats = VideoFormat.supportedByHost(
            serverCodecModeSupport: Int(SCM_HEVC_REXT8_444 | SCM_HEVC_REXT10_444 | SCM_H264_HIGH8_444))
        #expect(formats == [.h265Rext8_444, .h265Rext10_444, .h264High8_444])
    }

    @Test func everyAdvertisedBitTranslates() {
        let all = Int(SCM_H264 | SCM_HEVC | SCM_HEVC_MAIN10 | SCM_AV1_MAIN8 | SCM_AV1_MAIN10
            | SCM_H264_HIGH8_444 | SCM_HEVC_REXT8_444 | SCM_HEVC_REXT10_444
            | SCM_AV1_HIGH8_444 | SCM_AV1_HIGH10_444)
        let formats = VideoFormat.supportedByHost(serverCodecModeSupport: all)
        #expect(formats.rawValue
            == VIDEO_FORMAT_H264 | VIDEO_FORMAT_H264_HIGH8_444
            | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H265_MAIN10
            | VIDEO_FORMAT_H265_REXT8_444 | VIDEO_FORMAT_H265_REXT10_444
            | VIDEO_FORMAT_AV1_MAIN8 | VIDEO_FORMAT_AV1_MAIN10
            | VIDEO_FORMAT_AV1_HIGH8_444 | VIDEO_FORMAT_AV1_HIGH10_444)
        // Bits above the advertised set are ignored rather than mistranslated.
        #expect(VideoFormat.supportedByHost(serverCodecModeSupport: 0x0080_0000) == [])
    }
}

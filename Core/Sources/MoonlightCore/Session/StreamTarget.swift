import CMoonlight
import Foundation

/// Everything the C core has to be told about the host it is connecting to.
///
/// Every field here comes out of an HTTP exchange that already happened:
/// `address` from the host record, `appVersion`, `gfeVersion` and
/// `serverCodecModeSupport` from `/serverinfo`, `rtspSessionUrl` from the
/// `/launch` or `/resume` reply. Nothing in this type is a preference.
public struct StreamTarget: Sendable, Hashable {
    /// Host name or IP the host answers on. The core resolves it again itself,
    /// so it must be a name or literal, not a URL.
    public var address: String
    /// The `appversion` element of `/serverinfo`, verbatim. The core parses it
    /// into a four-part version quad and gates a dozen protocol behaviours on
    /// it, so a truncated or invented value silently changes the wire format.
    public var appVersion: String
    /// The `GfeVersion` element, if the host sent one. Sunshine does not.
    public var gfeVersion: String?
    /// The `sessionUrl0` element from the `/launch` or `/resume` reply. The
    /// core reads the RTSP port out of it and falls back to 9412 when it is
    /// absent or unparseable.
    public var rtspSessionUrl: String?
    /// The `ServerCodecModeSupport` element. The core refuses to start a
    /// connection when this is 0, so a host that did not report it cannot be
    /// streamed from until the serverinfo parse produces a real value.
    public var serverCodecModeSupport: Int

    public init(address: String,
                appVersion: String,
                gfeVersion: String? = nil,
                rtspSessionUrl: String? = nil,
                serverCodecModeSupport: Int) {
        self.address = address
        self.appVersion = appVersion
        self.gfeVersion = gfeVersion
        self.rtspSessionUrl = rtspSessionUrl
        self.serverCodecModeSupport = serverCodecModeSupport
    }

    /// Catches the two values the core rejects outright, so the failure names
    /// the missing serverinfo field instead of surfacing as `-1` from a stage
    /// that never ran.
    func validate() throws {
        if address.isEmpty {
            throw SessionError.invalidSettings("The host has no address to connect to.")
        }
        if appVersion.isEmpty {
            throw SessionError.invalidSettings("The host did not report an app version.")
        }
        if serverCodecModeSupport == 0 {
            throw SessionError.invalidSettings("The host did not report which codecs it supports.")
        }
    }
}

/// The AES key that ties a `/launch` request to the connection that follows.
///
/// The host is told the key in the launch query and the C core is told it in
/// `STREAM_CONFIGURATION`; if the two disagree the stream fails somewhere deep
/// in RTSP with nothing useful to say. So this type produces both forms from
/// one value: ``launchQueryItems`` for the request, and the bytes the session
/// copies into the config.
///
/// The IV is not independent. `remoteInputAesIv` is the key ID written
/// big-endian into the first four bytes with the remaining twelve left zero,
/// which is how the core reads it back
/// (`AudioStream.c` byte-swaps those four bytes into the audio encryption IV,
/// and `InputStream.c` uses the whole sixteen as the input stream's starting
/// IV). That is why the key ID is part of this type rather than a separate
/// argument.
public struct RemoteInputKey: Sendable, Hashable {
    /// Exactly 16 bytes: AES-128.
    public var key: Data
    /// Sent as `rikeyid` in decimal and used as the IV.
    public var keyID: Int32

    public init(key: Data, keyID: Int32) {
        self.key = key
        self.keyID = keyID
    }

    /// A fresh key for one launch.
    ///
    /// The key ID is non-negative. It only has to be unique per session, and
    /// keeping it off the negative half of `Int32` avoids sending a minus sign
    /// in a query parameter that some hosts read as unsigned. Other Moonlight
    /// clients do send negative values, so a host that only accepts them is
    /// not a thing that exists; this is caution, not a workaround.
    public static func random() -> RemoteInputKey {
        RemoteInputKey(key: PairingCrypto.randomBytes(count: 16),
                       keyID: Int32.random(in: 0...Int32.max))
    }

    /// `rikey` as lowercase hex and `rikeyid` in decimal, to append to the
    /// `/launch` query. The host stores them and uses them to decrypt the
    /// input stream this session will open.
    public var launchQueryItems: [URLQueryItem] {
        [
            URLQueryItem(name: "rikey", value: PairingCrypto.hexEncode(key)),
            URLQueryItem(name: "rikeyid", value: String(keyID))
        ]
    }

    func validate() throws {
        if key.count != 16 {
            throw SessionError.invalidSettings(
                "The remote input key must be 16 bytes, not \(key.count).")
        }
    }

    /// Writes the key and the derived IV into the C config's fixed-size arrays.
    func fill(_ config: inout STREAM_CONFIGURATION) {
        withUnsafeMutableBytes(of: &config.remoteInputAesKey) { destination in
            for (index, byte) in key.prefix(16).enumerated() {
                destination[index] = byte
            }
        }
        var identifier = keyID.bigEndian
        withUnsafeMutableBytes(of: &config.remoteInputAesIv) { destination in
            withUnsafeBytes(of: &identifier) { source in
                // Only the first four bytes are populated; the rest stay zero
                // because LiInitializeStreamConfiguration cleared them.
                for index in 0..<source.count {
                    destination[index] = source[index]
                }
            }
        }
    }
}

import Foundation
import Testing

@testable import MoonlightCore

/// Pins the ICC parsing that decides Caracal Color's branch and fills its
/// parametric fallback. The fixture is the stock Apple "Display P3" profile
/// exactly as `CGDisplayCopyColorSpace().copyICCData()` returns it for an
/// external HDR monitor — 536 bytes, v4 matrix-shaper, shared `para` TRC,
/// Bradford chad.
@Suite struct DisplayProfileParserTests {
    /// The stock Display P3 profile, byte for byte.
    static let displayP3 = Data(base64Encoded: [
        "AAACGGFwcGwEAAAAbW50clJHQiBYWVogB+YAAQABAAAAAAAAYWNzcEFQUEwAAAAAQVBQTAAAAAAA",
        "AAAAAAAAAAAAAAAAAPbWAAEAAAAA0y1hcHBsAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAKZGVzYwAAAPwAAAAwY3BydAAAASwAAABQd3RwdAAAAXwAAAAUclhZ",
        "WgAAAZAAAAAUZ1hZWgAAAaQAAAAUYlhZWgAAAbgAAAAUclRSQwAAAcwAAAAgY2hhZAAAAewAAAAs",
        "YlRSQwAAAcwAAAAgZ1RSQwAAAcwAAAAgbWx1YwAAAAAAAAABAAAADGVuVVMAAAAUAAAAHABEAGkA",
        "cwBwAGwAYQB5ACAAUAAzbWx1YwAAAAAAAAABAAAADGVuVVMAAAA0AAAAHABDAG8AcAB5AHIAaQBn",
        "AGgAdAAgAEEAcABwAGwAZQAgAEkAbgBjAC4ALAAgADIAMAAyADJYWVogAAAAAAAA9tUAAQAAAADT",
        "LFhZWiAAAAAAAACD3wAAPb////+7WFlaIAAAAAAAAEq/AACxNwAACrlYWVogAAAAAAAAKDgAABEL",
        "AADIuXBhcmEAAAAAAAMAAAACZmYAAPKnAAANWQAAE9AAAApbc2YzMgAAAAAAAQxCAAAF3v//8yYA",
        "AAeTAAD9kP//+6L///2jAAAD3AAAwG4=",
    ].joined())!

    @Test func displayP3ParsesAsAMatrixShaper() throws {
        let summary = try #require(DisplayProfileParser.summarize(Self.displayP3))
        #expect(summary.isMatrixShaper)
    }

    /// The colorants in the file are D50-adapted; the parser un-adapts them
    /// through the profile's own chad matrix. What must come back are the P3
    /// primaries and the D65 white — the panel identity the compositor
    /// matches against, to the same precision the measurement loop resolved
    /// them on the glass.
    @Test func displayP3NativePrimariesComeBackAsP3() throws {
        let summary = try #require(DisplayProfileParser.summarize(Self.displayP3))
        let red = try #require(summary.redXY)
        let green = try #require(summary.greenXY)
        let blue = try #require(summary.blueXY)
        let white = try #require(summary.whiteXY)
        #expect(abs(red[0] - 0.680) < 0.002 && abs(red[1] - 0.320) < 0.002)
        #expect(abs(green[0] - 0.265) < 0.002 && abs(green[1] - 0.690) < 0.002)
        #expect(abs(blue[0] - 0.150) < 0.002 && abs(blue[1] - 0.060) < 0.002)
        #expect(abs(white[0] - 0.3127) < 0.002 && abs(white[1] - 0.3290) < 0.002)
    }

    @Test func displayP3CurveClassifiesAsSRGB() throws {
        let summary = try #require(DisplayProfileParser.summarize(Self.displayP3))
        #expect(summary.transfer == "srgb")
    }

    @Test func truncationIsRejectedNotTrapped() {
        for length in [0, 4, 127, 128, 131, 200] {
            #expect(DisplayProfileParser.summarize(Self.displayP3.prefix(length)) == nil)
        }
    }

    /// A tag whose offset points past the end of the file is the classic
    /// hostile shape. The size header also has to lie for the parser to even
    /// consider the buffer, so both are corrupted together.
    @Test func outOfBoundsTagOffsetIsRejected() {
        var hostile = Self.displayP3
        // First tag entry's offset field lives at 128 + 4 + 4.
        let offsetField = 136
        hostile[offsetField] = 0xFF
        hostile[offsetField + 1] = 0xFF
        #expect(DisplayProfileParser.summarize(hostile) == nil)
    }

    /// A slice of a larger Data keeps the parent's indices, so its first byte is
    /// not at 0. The signature check used to index from 0 and rejected it.
    @Test func aDataSliceParsesLikeTheWholeBuffer() {
        let padded = Data([0xAA, 0xBB, 0xCC]) + Self.displayP3
        let slice = padded.dropFirst(3)
        #expect(slice.startIndex == 3)
        #expect(DisplayProfileParser.summarize(slice)?.isMatrixShaper == true)
    }

    /// A `curv` table of two entries is a straight ramp. The midpoint fit
    /// divides by log(1) there, which gave the host a NaN gamma that
    /// JSONEncoder refuses, so the whole apply failed to send.
    @Test func aTwoEntryCurveIsLinearNotNaN() throws {
        var profile = Self.displayP3
        let offset = try #require(Self.tagOffset("rTRC", in: profile))
        // 'curv', reserved, count 2, entries 0 and 65535. The shared `para` tag
        // it overwrites is 32 bytes, so the tag table stays valid.
        let curv: [UInt8] = [0x63, 0x75, 0x72, 0x76, 0, 0, 0, 0, 0, 0, 0, 2, 0x00, 0x00, 0xFF, 0xFF]
        for (index, byte) in curv.enumerated() {
            profile[offset + index] = byte
        }
        let summary = try #require(DisplayProfileParser.summarize(profile))
        #expect(summary.transfer == "gamma")
        #expect(summary.gamma == 1.0)
    }

    /// The data offset of the first tag named `signature`, read the way the
    /// parser reads the table: a count at 128, then 12 bytes per entry.
    private static func tagOffset(_ signature: String, in profile: Data) -> Int? {
        func u32(_ at: Int) -> Int {
            (Int(profile[at]) << 24) | (Int(profile[at + 1]) << 16)
                | (Int(profile[at + 2]) << 8) | Int(profile[at + 3])
        }
        for index in 0 ..< u32(128) {
            let entry = 132 + index * 12
            if String(decoding: profile[entry ..< entry + 4], as: UTF8.self) == signature {
                return u32(entry + 4)
            }
        }
        return nil
    }

    @Test func aSizeHeaderThatLiesIsRejected() {
        var hostile = Self.displayP3
        hostile[0] = 0x00
        hostile[1] = 0x00
        hostile[2] = 0x00
        hostile[3] = 0x10
        #expect(DisplayProfileParser.summarize(hostile) == nil)
    }
}

/// Pins the wire shapes shared with Caracal's `color_profile_mirror`.
@Suite struct ColorMirrorProtocolTests {
    @Test func requestCarriesTheWireNames() throws {
        let request = ColorMirrorRequest(
            mode: "sdr",
            iccData: Data([0x01, 0x02]),
            profileIsMatrixShaper: true,
            profileName: "Display P3",
            parametric: ColorMirrorParametric(
                redXY: [0.680, 0.320], greenXY: [0.265, 0.690],
                blueXY: [0.150, 0.060], whiteXY: [0.3127, 0.3290],
                transfer: "srgb", gamma: 2.2,
                maxLuminanceNits: 718, minLuminanceNits: 0, sdrWhiteNits: 200))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
        let object = try #require(json)
        #expect(object["mode"] as? String == "sdr")
        #expect(object["iccBase64"] as? String == Data([0x01, 0x02]).base64EncodedString())
        #expect(object["profileIsMatrixShaper"] as? Bool == true)
        #expect(object["profileName"] as? String == "Display P3")
        let parametric = try #require(object["parametric"] as? [String: Any])
        #expect(parametric["redXY"] as? [Double] == [0.680, 0.320])
        #expect(parametric["transfer"] as? String == "srgb")
        #expect(parametric["sdrWhiteNits"] as? Int == 200)
    }

    @Test func hostReplyParses() throws {
        let body = #"{"applied":true,"mechanism":"srgb","slot":"standard","source":"icc","hostDisplayMode":"SDR","profile":"caracal-color-a1b2c3.icm"}"#
        let reply = try JSONDecoder().decode(ColorMirrorReply.self, from: Data(body.utf8))
        #expect(reply.applied)
        #expect(reply.mechanism == "srgb")
        #expect(reply.slot == "standard")
        #expect(reply.source == "icc")
        #expect(reply.hostDisplayMode == "SDR")
        #expect(reply.error == nil)
    }

    /// The guard replies (`409 {"error":"no_active_session"}`) are bare
    /// tokens, not the full shape. The client decodes the full shape first
    /// and falls back to the bare one, and this is the test that keeps the
    /// two from being conflated.
    @Test func aBareErrorIsNotAFullReply() {
        let body = #"{"error":"no_active_session"}"#
        #expect((try? JSONDecoder().decode(ColorMirrorReply.self, from: Data(body.utf8))) == nil)
    }
}

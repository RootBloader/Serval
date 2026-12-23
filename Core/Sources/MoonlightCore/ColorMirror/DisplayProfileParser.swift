import Foundation

/// Reads the pieces of a display ICC profile that Caracal Color sends.
///
/// This is deliberately a byte-level parser rather than a ColorSync wrapper:
/// the two questions it answers — is this profile a matrix-shaper, and what
/// are its native primaries and curve — are questions about tags, and parsing
/// the tags directly is what lets ``Scripts/test-core.sh`` pin the answers
/// against a real profile with no display attached. The cLUT sampling
/// fallback, which genuinely needs ColorSync, lives in the app target.
///
/// Only the shapes a display profile can carry are understood: XYZ colorant
/// tags, an `sf32` chromatic adaptation matrix, and `para`/`curv` tone
/// curves. Everything else is opaque and stays in the raw bytes the host
/// copies verbatim.
public enum DisplayProfileParser {

    /// One parsed profile, as far as Caracal Color needs to see it.
    public struct Summary: Sendable, Hashable {
        /// True when the profile carries matrix-shaper tags and no `A2B0`
        /// LUT pipeline. The host copies the raw ICC only when this holds;
        /// otherwise it falls back to the parametric block.
        public var isMatrixShaper: Bool
        /// Native (illuminant-relative) chromaticities, un-adapted from the
        /// profile's D50 PCS through the inverse of its own `chad` matrix.
        /// Nil when the tags to derive them are missing.
        public var redXY: [Double]?
        public var greenXY: [Double]?
        public var blueXY: [Double]?
        public var whiteXY: [Double]?
        /// "srgb", "gamma", or "bt709" — the classified tone curve.
        public var transfer: String
        /// The exponent when `transfer` is "gamma".
        public var gamma: Double
    }

    /// Parse a profile. Returns nil for anything that is not a plausible ICC
    /// file; a truncated or hostile buffer must never trap.
    public static func summarize(_ icc: Data) -> Summary? {
        guard let tags = tagTable(icc) else { return nil }

        let hasLUTPipeline = tags["A2B0"] != nil
        let colorantSignatures = ["rXYZ", "gXYZ", "bXYZ"]
        let curveSignatures = ["rTRC", "gTRC", "bTRC"]
        let hasMatrixTags = colorantSignatures.allSatisfy { tags[$0] != nil }
            && curveSignatures.allSatisfy { tags[$0] != nil }
        let isMatrixShaper = hasMatrixTags && !hasLUTPipeline

        var summary = Summary(isMatrixShaper: isMatrixShaper,
                              redXY: nil, greenXY: nil, blueXY: nil, whiteXY: nil,
                              transfer: "srgb", gamma: 2.2)

        // Native chromaticities. Colorants in a v4 display profile are stored
        // adapted to the D50 PCS; the profile's own chad matrix is the
        // adaptation it used, so its inverse takes them back to the panel's
        // native illuminant. A profile without chad already stores native
        // values (v2 style), and the identity fallback handles it.
        if isMatrixShaper,
           let red = xyzValues(tags["rXYZ"]),
           let green = xyzValues(tags["gXYZ"]),
           let blue = xyzValues(tags["bXYZ"]) {
            let adaptation = matrix3x3(tags["chad"]) ?? identity3x3
            if let inverse = invert3x3(adaptation) {
                let nativeRed = multiply(inverse, red)
                let nativeGreen = multiply(inverse, green)
                let nativeBlue = multiply(inverse, blue)
                // The native white is the sum of the native colorants: the
                // matrix maps device (1,1,1) to the panel's white.
                let nativeWhite = [nativeRed[0] + nativeGreen[0] + nativeBlue[0],
                                   nativeRed[1] + nativeGreen[1] + nativeBlue[1],
                                   nativeRed[2] + nativeGreen[2] + nativeBlue[2]]
                summary.redXY = chromaticity(nativeRed)
                summary.greenXY = chromaticity(nativeGreen)
                summary.blueXY = chromaticity(nativeBlue)
                summary.whiteXY = chromaticity(nativeWhite)
            }
        }

        if let trc = tags["rTRC"] {
            let classified = classifyCurve(trc)
            summary.transfer = classified.transfer
            summary.gamma = classified.gamma
        }
        return summary
    }

    // MARK: - Tag table

    private static func tagTable(_ icc: Data) -> [String: Data]? {
        let header = 128
        guard icc.count > header + 4 else { return nil }
        // Compared as Int: `UInt32(icc.count)` would trap on a buffer past 4 GiB.
        guard Int(readU32(icc, 0)) == icc.count else { return nil }
        // 'acsp'. Indexed from `startIndex` like every other read here, because a
        // Data slice does not start at 0.
        let magic = icc.startIndex + 36
        guard icc[magic] == 0x61, icc[magic + 1] == 0x63,
              icc[magic + 2] == 0x73, icc[magic + 3] == 0x70 else {
            return nil
        }
        let count = Int(readU32(icc, header))
        guard count > 0, count <= 1024 else { return nil }
        let tableEnd = header + 4 + count * 12
        guard icc.count >= tableEnd else { return nil }

        var tags: [String: Data] = [:]
        for index in 0 ..< count {
            let entry = header + 4 + index * 12
            let signature = String(bytes: icc[icc.startIndex + entry ..< icc.startIndex + entry + 4],
                                   encoding: .ascii) ?? ""
            let offset = Int(readU32(icc, entry + 4))
            let size = Int(readU32(icc, entry + 8))
            guard offset >= tableEnd, size >= 8, offset + size <= icc.count else { return nil }
            tags[signature] = icc.subdata(in: icc.startIndex + offset ..< icc.startIndex + offset + size)
        }
        return tags
    }

    private static func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24) | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8) | UInt32(data[base + 3])
    }

    private static func readS15F16(_ data: Data, _ offset: Int) -> Double {
        Double(Int32(bitPattern: readU32(data, offset))) / 65536.0
    }

    // MARK: - Tag decoding

    /// An `XYZ ` tag's three values.
    private static func xyzValues(_ tag: Data?) -> [Double]? {
        guard let tag, tag.count >= 20,
              tag.prefix(4).elementsEqual("XYZ ".utf8) else { return nil }
        return [readS15F16(tag, 8), readS15F16(tag, 12), readS15F16(tag, 16)]
    }

    /// An `sf32` tag holding a row-major 3x3 matrix.
    private static func matrix3x3(_ tag: Data?) -> [Double]? {
        guard let tag, tag.count >= 8 + 36,
              tag.prefix(4).elementsEqual("sf32".utf8) else { return nil }
        return (0 ..< 9).map { readS15F16(tag, 8 + $0 * 4) }
    }

    private static let identity3x3: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

    private static func invert3x3(_ m: [Double]) -> [Double]? {
        let det = m[0] * (m[4] * m[8] - m[5] * m[7])
            - m[1] * (m[3] * m[8] - m[5] * m[6])
            + m[2] * (m[3] * m[7] - m[4] * m[6])
        guard abs(det) > 1e-12 else { return nil }
        let inv = 1.0 / det
        return [
            (m[4] * m[8] - m[5] * m[7]) * inv,
            (m[2] * m[7] - m[1] * m[8]) * inv,
            (m[1] * m[5] - m[2] * m[4]) * inv,
            (m[5] * m[6] - m[3] * m[8]) * inv,
            (m[0] * m[8] - m[2] * m[6]) * inv,
            (m[2] * m[3] - m[0] * m[5]) * inv,
            (m[3] * m[7] - m[4] * m[6]) * inv,
            (m[1] * m[6] - m[0] * m[7]) * inv,
            (m[0] * m[4] - m[1] * m[3]) * inv,
        ]
    }

    private static func multiply(_ m: [Double], _ v: [Double]) -> [Double] {
        [m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
         m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
         m[6] * v[0] + m[7] * v[1] + m[8] * v[2]]
    }

    private static func chromaticity(_ xyz: [Double]) -> [Double]? {
        let sum = xyz[0] + xyz[1] + xyz[2]
        guard sum > 1e-9 else { return nil }
        return [xyz[0] / sum, xyz[1] / sum]
    }

    // MARK: - Curve classification

    /// The sRGB parametric constants, as Apple's own profiles carry them
    /// (`para` type 3: g, a, b, c, d).
    private static let srgbParams: [Double] = [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045]
    private static let bt709Params: [Double] = [1 / 0.45, 1 / 1.099, 0.099 / 1.099, 1 / 4.5, 0.081]

    private static func classifyCurve(_ tag: Data) -> (transfer: String, gamma: Double) {
        if tag.prefix(4).elementsEqual("para".utf8), tag.count >= 12 {
            let function = (UInt16(tag[tag.startIndex + 8]) << 8) | UInt16(tag[tag.startIndex + 9])
            let available = (tag.count - 12) / 4
            let params = (0 ..< available).map { readS15F16(tag, 12 + $0 * 4) }
            switch function {
            case 0 where params.count >= 1:
                return ("gamma", params[0])
            case 3 where params.count >= 5:
                if matches(params, srgbParams) { return ("srgb", 2.2) }
                if matches(params, bt709Params) { return ("bt709", 2.2) }
                // An unfamiliar piecewise curve: its exponent is the closest
                // honest single number, and the host's closed vocabulary
                // treats it as a plain gamma.
                return ("gamma", params[0])
            default:
                return ("srgb", 2.2)
            }
        }
        if tag.prefix(4).elementsEqual("curv".utf8), tag.count >= 12 {
            let count = Int(readU32(tag, 8))
            if count == 0 { return ("gamma", 1.0) }
            // Two entries interpolate linearly between the endpoints. The
            // midpoint fit below divides by log(x) with x = 1 here, which is
            // zero, and the NaN or infinity it produced made the request body
            // unencodable as JSON.
            if count == 2 { return ("gamma", 1.0) }
            if count == 1, tag.count >= 14 {
                // One entry is a u8.8 fixed-point exponent.
                let raw = (UInt16(tag[tag.startIndex + 12]) << 8) | UInt16(tag[tag.startIndex + 13])
                return ("gamma", Double(raw) / 256.0)
            }
            if tag.count >= 12 + count * 2, count >= 2 {
                // Fit an exponent at the table's midpoint. Good enough for
                // classification; the host's cLUT branch has the loose
                // tolerance to match.
                let mid = count / 2
                let raw = (UInt16(tag[tag.startIndex + 12 + mid * 2]) << 8)
                    | UInt16(tag[tag.startIndex + 12 + mid * 2 + 1])
                let x = Double(mid) / Double(count - 1)
                let y = Double(raw) / 65535.0
                if x > 0.01, y > 0.0001 {
                    let fitted = log(y) / log(x)
                    if abs(fitted - 2.2) < 0.05 { return ("gamma", 2.2) }
                    return ("gamma", (fitted * 100).rounded() / 100)
                }
            }
        }
        return ("srgb", 2.2)
    }

    private static func matches(_ a: [Double], _ b: [Double]) -> Bool {
        guard a.count >= b.count else { return false }
        return zip(a, b).allSatisfy { abs($0 - $1) < 0.002 }
    }
}

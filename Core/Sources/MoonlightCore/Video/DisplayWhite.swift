import CoreGraphics
import Foundation
import IOKit

/// The SDR white level Caracal Color asks the host for, & where it came from.
///
/// The macOS video layer puts PQ 203 nits on SDR white on an external HDR10
/// monitor at every brightness (measured within 1.4%). A built-in panel does
/// that only while its own SDR white is at or under 203 nits. On a 500-nit
/// panel with 2x potential HDR headroom, a PQ grey of 203 nits showed at 1.02
/// of SDR white with the panel's white at 39 nits, 0.773 at 236 nits & 0.539
/// at 504 nits. The level that lands on white there is the larger of 203 & the
/// panel's SDR white.
///
/// It's read once, for the launch or resume request. The host keeps that level
/// until the stream ends, so a brightness change on a built-in panel during a
/// stream isn't followed.
public struct DisplayWhite: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// The `stream.hdrReferenceWhiteNits` default.
        case override
        /// A display that isn't built in, which gets 203.
        case monitor
        /// The built-in panel's SDR white when it was read, in nits.
        case builtInPanel(whiteNits: Int)
        /// A built-in panel whose SDR white couldn't be read, which gets 203.
        case builtInUnread
    }

    /// The level to send, in nits.
    public let nits: Int
    public let source: Source

    /// What Windows accepts for its SDR content brightness, in nits.
    public static let hostRange = 80...480

    /// A built-in panel's SDR white outside 2 to 2000 nits is an unset or
    /// miscoded field, not a brightness: the unset levels beside it in the
    /// registry hold 2^64 - 1.
    static let plausibleWhiteNits = 2.0...2000.0

    /// Nits from a registry number in 16.16 fixed point, where 15487252 is
    /// 236.3. Nil for anything that isn't a number or isn't a plausible white.
    static func whiteNits(fixedPoint value: Any?) -> Double? {
        guard let raw = (value as? NSNumber)?.doubleValue else { return nil }
        let nits = raw / 65536
        guard nits.isFinite, plausibleWhiteNits.contains(nits) else { return nil }
        return nits
    }

    /// The level that lands on a built-in panel's SDR white: the larger of 203
    /// & the panel's white, rounded, inside what the host accepts. A panel at
    /// 504 nits gets 480.
    static func level(builtInWhiteNits white: Double) -> Int {
        let wanted = Int(max(Double(VideoToolboxRenderer.referenceWhiteNits), white).rounded())
        return min(max(wanted, hostRange.lowerBound), hostRange.upperBound)
    }

    /// The built-in panel's SDR white, from the `external`, `DisplayAttributes`
    /// & `IOMFBBrightnessLevel` properties of every framebuffer in the
    /// registry.
    ///
    /// A monitor's framebuffer has an `IOMFBBrightnessLevel` too, with another
    /// meaning: one HDR10 monitor's held its `Luminance.MaxFrameAverage`. The
    /// built-in panel's framebuffer is the one that isn't marked `external` &
    /// whose `ProductAttributes` carry the vendor number Core Graphics gives
    /// for the built-in display. Its 64-bit `ProductID` isn't the Core Graphics
    /// model number, so the vendor is all there is to match. Two such
    /// framebuffers that disagree give nil.
    static func builtInWhiteNits(vendor: UInt32, framebuffers: [[String: Any]]) -> Double? {
        var whites: Set<Double> = []
        for framebuffer in framebuffers {
            guard (framebuffer["external"] as? Bool) != true,
                  let attributes = framebuffer["DisplayAttributes"] as? [String: Any],
                  let product = attributes["ProductAttributes"] as? [String: Any],
                  let listed = product["LegacyManufacturerID"] as? NSNumber,
                  UInt64(exactly: listed.doubleValue) == UInt64(vendor),
                  let white = whiteNits(fixedPoint: framebuffer["IOMFBBrightnessLevel"]) else { continue }
            whites.insert(white)
        }
        return whites.count == 1 ? whites.first : nil
    }

    /// The override wins on every display. Without one, only a built-in panel
    /// whose white was read moves off 203.
    static func resolve(override: Int?, isBuiltIn: Bool, vendor: UInt32,
                        framebuffers: [[String: Any]]) -> DisplayWhite {
        if let override {
            return DisplayWhite(nits: override, source: .override)
        }
        let reference = VideoToolboxRenderer.referenceWhiteNits
        guard isBuiltIn else {
            return DisplayWhite(nits: reference, source: .monitor)
        }
        guard let white = builtInWhiteNits(vendor: vendor, framebuffers: framebuffers) else {
            return DisplayWhite(nits: reference, source: .builtInUnread)
        }
        return DisplayWhite(nits: level(builtInWhiteNits: white),
                            source: .builtInPanel(whiteNits: Int(white.rounded())))
    }

    /// The `HDR-P03` line: the level sent & where it came from.
    public var logLine: String {
        let origin = switch source {
        case .override: "from the stream.hdrReferenceWhiteNits override"
        case .monitor: "fixed for a display that isn't built in"
        case .builtInPanel(let whiteNits): "from the built-in panel's white of \(whiteNits) nits"
        case .builtInUnread: "fixed because the built-in panel's white couldn't be read"
        }
        return "SDR white \(nits) nits, \(origin), asking the host to set it"
    }
}

extension DisplayWhite {
    /// The level for a stream on one display, reading the built-in panel's
    /// white from the I/O Registry when that's the display.
    ///
    /// On Apple silicon each display has an `IOMobileFramebuffer` service
    /// (`AppleCLCD2`). The built-in panel's `IOMFBBrightnessLevel` there is its
    /// current SDR white: 39 nits at a 35% brightness slider, 236 at 67% & 504
    /// at 100% on one 500-nit panel.
    /// - Parameter display: nil or 0 when the stream's display isn't known,
    ///   which counts as not built in.
    /// - Parameter override: `stream.hdrReferenceWhiteNits`, already checked
    ///   against ``hostRange``.
    public static func read(display: CGDirectDisplayID?, override: Int?) -> DisplayWhite {
        guard override == nil, let display, display != 0, CGDisplayIsBuiltin(display) != 0 else {
            return resolve(override: override, isBuiltIn: false, vendor: 0, framebuffers: [])
        }
        return resolve(override: nil, isBuiltIn: true, vendor: CGDisplayVendorNumber(display),
                       framebuffers: registryFramebuffers())
    }

    /// The three properties `builtInWhiteNits` reads, from every framebuffer.
    private static func registryFramebuffers() -> [[String: Any]] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [[String: Any]] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var properties: [String: Any] = [:]
            for key in ["external", "DisplayAttributes", "IOMFBBrightnessLevel"] {
                properties[key] = IORegistryEntryCreateCFProperty(
                    service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            found.append(properties)
        }
        return found
    }
}

import CoreGraphics
import Foundation
import IOKit

/// The brightest level a display's panel reaches, in nits, as the display
/// states it. HDR headroom moves with the brightness setting; this doesn't.
public struct DisplayPeak: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// `Luminance.Max` in the monitor's `DisplayAttributes`, which macOS
        /// fills from the HDR static metadata in the monitor's EDID.
        case monitorReport
        /// `lMaxProduct` in the built-in backlight's calibration.
        case builtInCalibration
    }

    public let nits: Int
    public let source: Source

    /// What `CGDisplayVendorNumber`, `CGDisplayModelNumber` &
    /// `CGDisplaySerialNumber` return for one display.
    struct Identity: Equatable {
        var vendor: UInt32
        var product: UInt32
        var serial: UInt32
    }

    /// Below 80 is under sRGB's SDR white, & 10,000 is the top of PQ. A value
    /// outside them is an unset or miscoded field, not a panel.
    static let plausibleNits = 80.0...10_000.0

    /// `lMaxProduct` was checked on a panel whose potential headroom is 2.0 &
    /// whose HDR goes no brighter than its SDR maximum, 525 nits. A built-in
    /// panel that reports more headroom than this shows HDR above its SDR
    /// maximum, & which of the two levels `lMaxProduct` holds there hasn't been
    /// measured.
    static let highestBuiltInHeadroomChecked = 2.1

    /// Nits from a registry number in 16.16 fixed point, where 65109115 is
    /// 993.5. Nil for anything that isn't a number or isn't a plausible peak.
    static func nits(fixedPoint value: Any?) -> Int? {
        guard let raw = (value as? NSNumber)?.doubleValue else { return nil }
        let nits = raw / 65536
        guard nits.isFinite, plausibleNits.contains(nits) else { return nil }
        return Int(nits.rounded())
    }

    /// The peak a monitor reports, from the `DisplayAttributes` of every
    /// framebuffer in the registry.
    ///
    /// The entry whose vendor, product & serial all match is the monitor. A
    /// monitor without a serial has none in the registry either, & Core
    /// Graphics gives 0 for it. When no serial matches, entries for the same
    /// vendor & product still describe the same model, so they count as long
    /// as they agree on the number.
    static func monitorPeak(for identity: Identity, displayAttributes: [[String: Any]]) -> Int? {
        var sameSerial: Set<Int> = []
        var sameModel: Set<Int> = []
        for attributes in displayAttributes {
            guard let product = attributes["ProductAttributes"] as? [String: Any],
                  whole(product["LegacyManufacturerID"]) == UInt64(identity.vendor),
                  whole(product["ProductID"]) == UInt64(identity.product),
                  let luminance = attributes["Luminance"] as? [String: Any],
                  let nits = nits(fixedPoint: luminance["Max"]) else { continue }
            sameModel.insert(nits)
            if (whole(product["SerialNumber"]) ?? 0) == UInt64(identity.serial) {
                sameSerial.insert(nits)
            }
        }
        let peaks = sameSerial.isEmpty ? sameModel : sameSerial
        return peaks.count == 1 ? peaks.first : nil
    }

    /// The built-in panel's peak, from each backlight's
    /// `backlight-calibration-parameters`.
    static func builtInPeak(calibrations: [[String: Any]], potentialHeadroom: Double) -> Int? {
        guard potentialHeadroom <= highestBuiltInHeadroomChecked else { return nil }
        let peaks = Set(calibrations.compactMap { nits(fixedPoint: $0["lMaxProduct"]) })
        return peaks.count == 1 ? peaks.first : nil
    }

    /// The built-in panel has no `Luminance` in its `DisplayAttributes`, & its
    /// 64-bit `ProductID` there isn't the model number Core Graphics gives, so
    /// it's found by being built in & read from the backlight.
    static func resolve(isBuiltIn: Bool, identity: Identity, potentialHeadroom: Double,
                        displayAttributes: [[String: Any]],
                        backlightCalibrations: [[String: Any]]) -> DisplayPeak? {
        if isBuiltIn {
            return builtInPeak(calibrations: backlightCalibrations, potentialHeadroom: potentialHeadroom)
                .map { DisplayPeak(nits: $0, source: .builtInCalibration) }
        }
        return monitorPeak(for: identity, displayAttributes: displayAttributes)
            .map { DisplayPeak(nits: $0, source: .monitorReport) }
    }

    /// A registry number as an unsigned integer. A negative one or a fraction
    /// matches nothing.
    private static func whole(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber else { return nil }
        return UInt64(exactly: number.doubleValue)
    }
}

extension DisplayPeak {
    /// Reads the peak for one display from the I/O Registry, or nil when the
    /// registry doesn't hold one that passes the checks above.
    ///
    /// On Apple silicon each display has an `IOMobileFramebuffer` service
    /// (`AppleCLCD2`) with a `DisplayAttributes` property, & the built-in
    /// backlight is an `AppleARMBacklight` service.
    /// - Parameter potentialHeadroom: the screen's
    ///   `maximumPotentialExtendedDynamicRangeColorComponentValue`.
    public static func read(display: CGDirectDisplayID, potentialHeadroom: Double) -> DisplayPeak? {
        let isBuiltIn = CGDisplayIsBuiltin(display) != 0
        return resolve(
            isBuiltIn: isBuiltIn,
            identity: Identity(vendor: CGDisplayVendorNumber(display),
                               product: CGDisplayModelNumber(display),
                               serial: CGDisplaySerialNumber(display)),
            potentialHeadroom: potentialHeadroom,
            displayAttributes: isBuiltIn ? [] : registryDictionaries(
                serviceClass: "IOMobileFramebuffer", key: "DisplayAttributes"),
            backlightCalibrations: isBuiltIn ? registryDictionaries(
                serviceClass: "AppleARMBacklight", key: "backlight-calibration-parameters") : [])
    }

    /// One property from every service of a class, where it's a dictionary.
    private static func registryDictionaries(serviceClass: String, key: String) -> [[String: Any]] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(serviceClass),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [[String: Any]] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] {
                found.append(value)
            }
        }
        return found
    }
}

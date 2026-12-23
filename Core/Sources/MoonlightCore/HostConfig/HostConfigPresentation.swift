import Foundation

/// A group of rows the Host setup tab renders, in the fixed order both front
/// ends agreed on.
public struct HostConfigSection: Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var keys: [HostConfigKey]
}

/// Which guard a `lockout` key gets before a write. Treatment is
/// confirm-and-revert, not exclusion.
public enum HostConfigHazard: Sendable, Hashable {
    /// `address_family`, `external_ip`: moves the address every
    /// paired device connects to. Retype to confirm, standing revert after.
    case endpointMover
    /// `pkey`, `cert`: a wrong path breaks the trust paired clients pin.
    /// Retype to confirm; the revert offer clears after the next successful
    /// paired config fetch.
    case identityPath
    /// `lan_encryption_mode`, `wan_encryption_mode`: plain confirm naming
    /// what mode 2 refuses. Next-stream class, so a bad value reverts from
    /// the same row.
    case encryptionMode
    /// A lockout key this client predates. Gets the strongest treatment,
    /// retype to confirm, rather than a guess at a softer one.
    case unknownLockout
}

/// The layout rules the tab renders by: section order, the simple set, row
/// visibility, hazard classes, and what a row shows when the file has no
/// value. Pure functions over the document so the tests can pin each rule.
public enum HostConfigPresentation {
    /// Group id to section title, in render order, matching Caracal's
    /// `RowCatalog.Sections` entry for entry. A group the host serves that this
    /// table does not know appends at the end in serve order, so a new host
    /// group appears without a client release.
    ///
    /// The Vulkan, VA-API and VideoToolbox sections are gone. Caracal builds
    /// those encoders under its Linux and Apple blocks and ships for Windows
    /// only, so the host stopped serving their keys. `retiredGroups` below is
    /// what keeps an older Caracal's copies of them off the tab; dropping a
    /// title alone would only cost the section its name.
    public static let sectionOrder: [(id: String, title: String)] = [
        ("capture", "Capture"),
        ("display_device", "Display"),
        ("video", "Video Limits"),
        ("encoder", "Encoder"),
        ("encoder_nvenc", "NVIDIA Encoder"),
        ("encoder_qsv", "Intel Encoder"),
        ("encoder_amd", "AMD Encoder"),
        ("audio", "Audio"),
        ("input", "Input"),
        ("stream", "Streaming"),
        ("server", "Server")
    ]

    /// The always-visible rows, by key, in order. Keys the schema does not
    /// serve are skipped: Headless (`virtual_display_mode`) stays dark until
    /// the host schema serves the key, rather than being faked client-side.
    ///
    /// This was nine rows. HDR, the encoder choice, the bitrate ceiling, the
    /// emulated controller type and the audio switch moved to Advanced: each
    /// one is a correct default that a working setup never touches, and the
    /// ones left decide what a stream even shows. Crate joined them because
    /// it is a feature somebody turns on or off, not a tuning value; its
    /// rate ceiling, which is one, stays under Advanced.
    ///
    /// Caracal's `RowCatalog.SimpleSet` is the same list, and the two are
    /// kept identical.
    public static let simpleKeys: [String] = [
        "virtual_display_mode",
        "output_name",
        "cursor_sync",
        "crate",
        "sunshine_name",
        "upnp"
    ]

    /// Whether a schema entry renders at all. Rows come from `keys` only; a
    /// `values` entry with no schema row is never rendered and never sent.
    /// A deprecated key is hidden unless the file still carries it, and then
    /// shows read-only so the user can see what the old config still says.
    public static func isVisible(_ key: HostConfigKey, in document: HostConfigDocument) -> Bool {
        !key.deprecated || document.values[key.name] != nil
    }

    /// The command rows, in serve order. They come out of the grouped
    /// sections because a button that runs something on the host does not
    /// belong in a column of values; the tab puts these at the top of the
    /// advanced area, where somebody looking for a way out of a broken state
    /// finds them first.
    public static func actionKeys(in document: HostConfigDocument) -> [HostConfigKey] {
        document.keys.filter { $0.isAction && isVisible($0, in: document) }
    }

    /// The visible schema entries, grouped into sections in the fixed order,
    /// unknown groups appended in serve order. Pass `excluding` to keep the
    /// simple set's rows out of the advanced area. Action keys are left out
    /// entirely; `actionKeys(in:)` serves them, and rendering them here too
    /// would show every command twice.
    /// Groups a host may still serve that this client deliberately does not
    /// render. A group missing from `sectionOrder` is normally shown under its
    /// own raw id, so that a host newer than this client can surface settings
    /// it has never heard of. That forward compatibility is the reason this set
    /// has to be explicit: without it, retiring a section here would not hide
    /// it, it would only cost it its title.
    ///
    /// `webui` is the host's legacy browser settings page. The host no longer
    /// builds it or serves its keys, so only an older Caracal sends them, and
    /// they configure an interface that no longer exists on either end.
    ///
    /// `encoder_vk`, `encoder_vaapi` and `encoder_vt` are the Vulkan, VA-API
    /// and VideoToolbox encoder settings. Caracal ships for Windows, where
    /// video.cpp builds none of those three encoders, so their keys reached a
    /// control that could not change a stream. A current host no longer serves
    /// them; this is what hides the ones an older host still sends.
    static let retiredGroups: Set<String> = [
        "webui", "encoder_vk", "encoder_vaapi", "encoder_vt"
    ]

    public static func sections(for document: HostConfigDocument,
                                excluding excluded: Set<String> = []) -> [HostConfigSection] {
        let visible = document.keys.filter {
            isVisible($0, in: document) && !excluded.contains($0.name) && !$0.isAction
        }
        var known: [String: [HostConfigKey]] = [:]
        var unknownOrder: [String] = []
        var unknown: [String: [HostConfigKey]] = [:]
        let knownIDs = Set(sectionOrder.map(\.id))
        for key in visible where !Self.retiredGroups.contains(key.group) {
            if knownIDs.contains(key.group) {
                known[key.group, default: []].append(key)
            } else {
                if unknown[key.group] == nil { unknownOrder.append(key.group) }
                unknown[key.group, default: []].append(key)
            }
        }
        var sections: [HostConfigSection] = sectionOrder.compactMap { entry in
            guard let keys = known[entry.id] else { return nil }
            return HostConfigSection(id: entry.id, title: entry.title, keys: keys)
        }
        for group in unknownOrder {
            sections.append(HostConfigSection(id: group, title: group, keys: unknown[group] ?? []))
        }
        return sections
    }

    /// What a row shows before anyone edits it: the file's raw value, else
    /// the schema default, else "Automatic" for the runtime-computed keys.
    /// Never a fabricated number.
    public static func displayValue(for key: HostConfigKey,
                                    in document: HostConfigDocument) -> String {
        if let raw = document.values[key.name] {
            return raw
        }
        guard let fallback = key.defaultValue else {
            return "Automatic"
        }
        return fallback.editableText
    }

    /// Whether the row takes edits at all. `global_prep_cmd` is refused by
    /// the host and never sent; a deprecated key still in the file shows what
    /// the old config says without offering to write it; a type this client
    /// predates has no control to edit it with; an action is pressed rather
    /// than edited, and its row renders a button instead of a value.
    public static func isEditable(_ key: HostConfigKey) -> Bool {
        if key.isReadOnly || key.deprecated { return false }
        if case .unknown = key.type { return false }
        if key.isAction { return false }
        return true
    }

    /// The hazard class for a key, nil for the ordinary ones.
    public static func hazard(for key: HostConfigKey) -> HostConfigHazard? {
        guard key.lockout else { return nil }
        switch key.name {
        // `external_ip` belongs here for the same reason `address_family` does: it is
        // the address paired clients are told to come back to from outside the
        // LAN. A wrong value shows up as a host that cannot be reached from
        // anywhere else, not as anything visible on this screen. It is
        // restart-class too, so the host keeps serving the old address until it
        // restarts and the standing Revert offer stays honest.
        case "address_family", "external_ip":
            return .endpointMover
        case "pkey", "cert":
            return .identityPath
        case "lan_encryption_mode", "wan_encryption_mode":
            return .encryptionMode
        default:
            return .unknownLockout
        }
    }

    /// Whether a hazard needs the new value retyped before the write.
    public static func requiresRetype(_ hazard: HostConfigHazard) -> Bool {
        switch hazard {
        case .endpointMover, .identityPath, .unknownLockout: return true
        case .encryptionMode: return false
        }
    }
}

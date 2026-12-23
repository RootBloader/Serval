import AppIntents
import AppKit
import Foundation
import MoonlightCore

// MARK: - Settings enums as intent pickers
//
// Mirrors of app and Core settings enums, same rule as `ServalIntents.swift`:
// the App Intents metadata processor can't read AppEnum cases from an imported
// framework, and it wants the choices declared beside the intents that use
// them. Raw values match the mirrored enum so the two map by name.

enum LaunchModeChoice: String, CaseIterable, AppEnum {
    case windowed, fullscreen
    var value: StreamLaunchMode { StreamLaunchMode(rawValue: rawValue) ?? .windowed }
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Open Streams"
    static let caseDisplayRepresentations: [LaunchModeChoice: DisplayRepresentation] = [
        .windowed: "In a window", .fullscreen: "Fullscreen",
    ]
}

enum AudioConfigurationChoice: String, CaseIterable, AppEnum {
    case stereo, surround51, surround71
    var value: AudioConfiguration { AudioConfiguration(rawValue: rawValue) ?? .stereo }
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Audio"
    static let caseDisplayRepresentations: [AudioConfigurationChoice: DisplayRepresentation] = [
        .stereo: "Stereo", .surround51: "5.1 surround", .surround71: "7.1 surround",
    ]
}

enum BitrateScopeChoice: String, CaseIterable, AppEnum {
    case local, remote
    /// Deliberately its own named case: writing both scopes is a choice the
    /// user makes by name, not something a single number does silently.
    case both

    var scopes: [NetworkScope] {
        switch self {
        case .local: [.local]
        case .remote: [.remote]
        case .both: [.local, .remote]
        }
    }

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Network"
    static let caseDisplayRepresentations: [BitrateScopeChoice: DisplayRepresentation] = [
        .local: "On this network", .remote: "Away from home", .both: "Both networks",
    ]
}

enum BitrateModeChoice: String, CaseIterable, AppEnum {
    case automatic, preset, custom
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Bitrate Mode"
    static let caseDisplayRepresentations: [BitrateModeChoice: DisplayRepresentation] = [
        .automatic: "Automatic (follow resolution and frame rate)",
        .preset: "Preset", .custom: "Custom (kbps)",
    ]
}

enum QualityPresetChoice: String, CaseIterable, AppEnum {
    case quality, balanced, performance
    var value: QualityPreset { QualityPreset(rawValue: rawValue) ?? .custom }
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
    static let caseDisplayRepresentations: [QualityPresetChoice: DisplayRepresentation] = [
        .quality: "Quality (325 Mbps)", .balanced: "Balanced (50 Mbps)",
        .performance: "Performance (15 Mbps)",
    ]
}

enum PointerModeChoice: String, CaseIterable, AppEnum {
    case relative, absolute
    var value: PointerMode { PointerMode(rawValue: rawValue) ?? .relative }
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Pointer"
    static let caseDisplayRepresentations: [PointerModeChoice: DisplayRepresentation] = [
        .relative: "Default (relative deltas)", .absolute: "Absolute positions",
    ]
}

enum GestureMappingChoice: String, CaseIterable, AppEnum {
    case scroll, touch, disabled
    var value: TrackpadGestureMapping { TrackpadGestureMapping(rawValue: rawValue) ?? .scroll }
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Two Fingers"
    static let caseDisplayRepresentations: [GestureMappingChoice: DisplayRepresentation] = [
        .scroll: "Scrolling", .touch: "Touches on the PC", .disabled: "Nothing",
    ]
}

/// The names the Display picker would show, so a Shortcut chooses among real
/// screens instead of typing blind.
struct DisplayNameOptionsProvider: DynamicOptionsProvider {
    @MainActor
    func results() async throws -> [String] {
        ["Window's display"] + NSScreen.screens.map(\.pickerName)
    }
}

// MARK: - Set Bitrate

struct SetBitrateIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Bitrate"
    static let description = IntentDescription("""
        Set the streaming bitrate for one network scope or both, the same way \
        Settings does: a preset, a custom number, or automatic. Applies to the \
        next stream.
        """)

    @Parameter(title: "Network", default: .both) var scope: BitrateScopeChoice
    @Parameter(title: "Mode", default: .preset) var mode: BitrateModeChoice
    @Parameter(title: "Preset") var preset: QualityPresetChoice?
    @Parameter(title: "Bitrate (kbps)") var kbps: Int?

    static var parameterSummary: some ParameterSummary {
        Switch(\.$mode) {
            Case(.preset) {
                Summary("Set \(\.$scope) bitrate to \(\.$preset)")
            }
            Case(.custom) {
                Summary("Set \(\.$scope) bitrate to \(\.$kbps) kbps")
            }
            DefaultCase {
                Summary("Set \(\.$scope) bitrate to \(\.$mode)")
            }
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let prefs = StreamPreferences.shared

        // Validate the whole request before writing any scope: "both" must
        // not apply the local half and then throw on the remote half.
        switch mode {
        case .preset:
            guard preset != nil else {
                throw ServalIntentError.invalidConfiguration(
                    "Pick a preset, or use the custom or automatic mode.")
            }
        case .custom:
            guard let kbps else {
                throw ServalIntentError.invalidConfiguration(
                    "Set a bitrate in kbps, or use a preset or the automatic mode.")
            }
            guard StreamLimits.bitrateRangeKbps.contains(kbps) else {
                throw ServalIntentError.invalidConfiguration(
                    "Bitrate must be between \(StreamLimits.bitrateRangeKbps.lowerBound) and \(StreamLimits.bitrateRangeKbps.upperBound) kbps, not \(kbps).")
            }
        case .automatic:
            break
        }

        for scope in scope.scopes {
            switch mode {
            case .automatic:
                prefs.useRecommendedBitrate(for: scope)
            case .preset:
                prefs.setQualityPreset(preset!.value, scope: scope)
            case .custom:
                switch scope {
                case .local: prefs.localBitrateKbps = kbps!
                case .remote: prefs.remoteBitrateKbps = kbps!
                }
            }
        }

        // Read back rather than echoed, so the reply is what was stored.
        let text = scope.scopes.map { Self.readout(for: $0, prefs: prefs) }
            .joined(separator: "; ")
        return .result(value: text, dialog: "\(text)")
    }

    /// One scope's bitrate as Settings would describe it.
    @MainActor
    static func readout(for scope: NetworkScope, prefs: StreamPreferences) -> String {
        let name = scope == .local ? "on this network" : "away from home"
        if prefs.bitrateIsAutomatic(for: scope) {
            return "\(name): automatic (\(prefs.bitrateKbps(for: scope)) kbps right now)"
        }
        let preset = prefs.qualityPreset(for: scope)
        let kbps = prefs.bitrateKbps(for: scope)
        return preset == .custom
            ? "\(name): \(kbps) kbps"
            : "\(name): \(preset.label) (\(kbps) kbps)"
    }
}

// MARK: - Configure Controls

struct ConfigureControlsIntent: AppIntent {
    static let title: LocalizedStringResource = "Configure Controls"
    static let description = IntentDescription("""
        Change Serval's pointer and input settings. Only the fields you set \
        change. Caracal Cursor applies to a running stream too; the rest apply \
        from the next stream.
        """)

    @Parameter(title: "Pointer") var pointerMode: PointerModeChoice?
    @Parameter(title: "Two fingers") var gestures: GestureMappingChoice?
    @Parameter(title: "Caracal Cursor") var caracalCursor: Bool?
    @Parameter(title: "Caracal Clipboard") var caracalClipboard: Bool?
    @Parameter(title: "Require modifier for Windows key") var suppressStartMenu: Bool?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let prefs = InputPreferences.shared
        let fields: [Any?] = [pointerMode, gestures, caracalCursor, caracalClipboard,
                              suppressStartMenu]
        guard fields.contains(where: { $0 != nil }) else {
            throw ServalIntentError.nothingToConfigure
        }
        var applied: [String] = []
        if let pointerMode {
            prefs.pointerMode = pointerMode.value
            applied.append("pointer=\(prefs.pointerMode.rawValue)")
        }
        if let gestures {
            prefs.gestureMapping = gestures.value
            applied.append("gestures=\(prefs.gestureMapping.rawValue)")
        }
        if let caracalCursor {
            prefs.caracalCursor = caracalCursor
            // The Settings toggle applies this to a running stream as it
            // changes; an intent should not be weaker than the toggle.
            // `AppModel.live` directly rather than `liveAppModel()`: a cold
            // launch cannot have an active stream, so there is nothing to
            // wait for.
            AppModel.live?.activeStream?.setCaracalCursorEnabled(caracalCursor)
            applied.append("caracalCursor=\(prefs.caracalCursor)")
        }
        if let caracalClipboard {
            prefs.caracalClipboard = caracalClipboard
            applied.append("caracalClipboard=\(prefs.caracalClipboard)")
        }
        if let suppressStartMenu {
            prefs.suppressesStartMenu = suppressStartMenu
            applied.append("requireModifierForWindowsKey=\(prefs.suppressesStartMenu)")
        }
        let text = "Applied " + applied.joined(separator: ", ")
        return .result(value: text, dialog: "\(text)")
    }
}

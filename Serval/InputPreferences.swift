import Foundation
import MoonlightCore
import Observation
import os

/// Shared copy for controls that appear in both Settings and the host page.
enum InputSettingsCopy {
    static let caracalCursor =
        "Syncs cursor between macOS & Windows. Uses macOS display calibration for multi-monitor."
    static let caracalClipboard =
        "Enables both macOS & Windows clipboard sync & editing shortcuts"
}

/// Everything the Controls tab writes.
///
/// Separate from `StreamPreferences`, which is video. Bindings are a document
/// on disk beside `hosts.json` rather than a `UserDefaults` value, because they
/// are structured, per host, and worth being able to read and repair by hand.
/// The scalars beside them stay in `UserDefaults` where every other preference
/// lives.
@MainActor
@Observable
final class InputPreferences {
    static let shared = InputPreferences()

    private enum Key {
        static let pointerMode = "input.pointerMode"
        static let gestureMapping = "input.gestureMapping"
        static let caracalCursor = "input.caracalCursor"
        static let caracalClipboard = "input.caracalClipboard"
        static let suppressStartMenu = "input.suppressStartMenu"
        static let crateRateMbps = "input.crateRateMbps"
    }


    // MARK: - Bindings

    /// The whole binding document. Saved on every change, the way `HostStore`
    /// saves the host list.
    var bindings: InputBindings {
        didSet {
            guard bindings != oldValue else { return }
            do {
                try store.save(bindings)
            } catch {
                ServalLog.failure(.bindingsSaveFailed, "could not save bindings: \(String(describing: error))")
            }
        }
    }

    private let store: InputBindingStore

    /// What is in force for one host, which is what the input controller is
    /// handed. Nil resolves the global set.
    func chords(for hostID: UUID?) -> [InputActionID: KeyChord] {
        bindings.resolved(for: hostID)
    }

    // MARK: - Trackpad and pointer

    /// Whether pointer motion travels as deltas (Default) or positions
    /// (Absolute). The Controls tab's two-way picker, and nothing else moves
    /// with it.
    var pointerMode: PointerMode {
        didSet { defaults.set(pointerMode.rawValue, forKey: Key.pointerMode) }
    }

    /// What two fingers do. Set on its own, not dragged along by the pointer
    /// picker.
    var gestureMapping: TrackpadGestureMapping {
        didSet { defaults.set(gestureMapping.rawValue, forKey: Key.gestureMapping) }
    }

    /// Whether Serval and Caracal hand the native pointer across the streamed
    /// display edge. Off keeps the ordinary captured-pointer behavior.
    var caracalCursor: Bool {
        didSet { defaults.set(caracalCursor, forKey: Key.caracalCursor) }
    }

    /// Whether this Mac and Windows share one clipboard and macOS editing
    /// shortcuts are translated for Windows while streaming. The host has the
    /// same clipboard switch, `clipboard_sync`, and either side turning it off
    /// stops text crossing between the two machines.
    var caracalClipboard: Bool {
        didSet { defaults.set(caracalClipboard, forKey: Key.caracalClipboard) }
    }

    /// What Crate will not transfer faster than, in megabits a second.
    ///
    /// A hundred and fifty by default. A copy is a background job competing
    /// with the stream it is running inside: both go over the same link, but
    /// only one of them is being watched, and a transfer allowed to take the
    /// whole pipe takes the video with it. A hundred and fifty moves a gigabyte
    /// in under a minute and leaves a streaming link most of its room. Fifty
    /// was the default before Finder showed a paste's real progress, and it
    /// made the same gigabyte take three minutes.
    ///
    /// ``crateRateRange``'s top value means no ceiling at all, for a link
    /// where the number would only get in the way. Applies to both
    /// directions, and to the next transfer rather than one already running.
    var crateRateMbps: Int {
        didSet {
            // Clamped in the setter, not at every reader. An Intent and a
            // `defaults write` can both put a number here that no slider
            // could, and one clamp on the way in is the difference between a
            // silly value and a transfer engine dividing by it.
            let held = min(max(crateRateMbps, Self.crateRateRange.lowerBound),
                           Self.crateRateRange.upperBound)
            if held != crateRateMbps {
                crateRateMbps = held
                return
            }
            guard crateRateMbps != oldValue else { return }
            defaults.set(crateRateMbps, forKey: Key.crateRateMbps)
        }
    }

    /// The slider's travel. The top stop is "no limit"; see ``crateCeilingMbps``.
    static let crateRateRange = 5 ... 1000
    static let crateRateDefaultMbps = 150

    /// What the transfer engine is actually given: zero for no ceiling.
    var crateCeilingMbps: Int {
        crateRateMbps >= Self.crateRateRange.upperBound ? 0 : crateRateMbps
    }

    /// Whether Command needs another key before it is sent as the Windows key.
    /// Win chords keep working either way.
    ///
    /// On by default. A Mac user reaches for Command constantly and lets it go
    /// without pressing anything else every time they change their mind, and on
    /// Windows each of those opens the Start menu over whatever is running.
    /// Nothing is lost by holding the bare press back: Win-E, Win-R and every
    /// other Win chord still arrive.
    var suppressesStartMenu: Bool {
        didSet { defaults.set(suppressesStartMenu, forKey: Key.suppressStartMenu) }
    }

    /// What the input controller is given. Serval applies no separate speed
    /// multiplier (sensitivity stays at the identity default). Ordinary game
    /// motion remains relative; Cursor Sync's desktop path maps the resulting
    /// Mac delta to the same fraction of the rendered viewport.
    var pointerConfiguration: PointerInputConfiguration {
        PointerInputConfiguration(pointerMode: pointerMode,
                                  gestureMapping: gestureMapping)
    }

    // MARK: - Init

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, store: InputBindingStore = InputBindingStore()) {
        self.defaults = defaults
        self.store = store
        bindings = store.load()

        // Relative, not absolute, where nothing is stored. Absolute positions
        // are ignored or misread by games that read the mouse through Raw
        // Input, so an absolute default made a fresh install wrong in exactly
        // the software people stream; relative deltas work everywhere, desktop
        // included.
        //
        // These two keys are also what carries the old three-preset setup
        // across. The preset's `didSet` wrote both of them every time it moved,
        // so anybody who had picked Desktop already has `absolute` and `touch`
        // on disk and keeps them; `input.trackpadPreset` is left behind
        // unread.
        pointerMode = defaults.string(forKey: Key.pointerMode)
            .flatMap(PointerMode.init(rawValue:)) ?? .relative
        gestureMapping = defaults.string(forKey: Key.gestureMapping)
            .flatMap(TrackpadGestureMapping.init(rawValue:)) ?? .scroll
        caracalCursor = defaults.object(forKey: Key.caracalCursor) as? Bool ?? true
        caracalClipboard = defaults.object(forKey: Key.caracalClipboard) as? Bool ?? true
        // `object(forKey:)` rather than `bool(forKey:)`: an absent key reads
        // false there, which is the opposite of this default. Anyone who has
        // switched it off keeps it off.
        suppressesStartMenu = defaults.object(forKey: Key.suppressStartMenu) as? Bool ?? true
        let storedRate = defaults.object(forKey: Key.crateRateMbps) as? Int
            ?? Self.crateRateDefaultMbps
        crateRateMbps = min(max(storedRate, Self.crateRateRange.lowerBound),
                            Self.crateRateRange.upperBound)
    }
}

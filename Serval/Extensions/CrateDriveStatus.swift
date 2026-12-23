import AppKit
import FSKit
import Observation
import SwiftUI

/// The Crate drive extension's state.
///
/// Shaped like ``FastlaneStatus`` and for the same reason: the one on/off
/// control is a switch in System Settings, under File System Extensions, and
/// an in-app toggle beside it would only lie about which was in charge. This
/// reads the real state from FSKit and opens the pane.
///
/// It exists at all because the drive is **off until somebody turns it on**,
/// in a pane they have no reason to have visited, and Serval cannot turn it on
/// for them. Without a row saying so, copying a file on the PC quietly carries
/// nothing and nobody learns why.
@MainActor
@Observable
final class CrateDriveStatus {
    enum State {
        /// FSKit does not list the module. The app bundle is incomplete, or
        /// macOS has not registered it yet.
        case notInstalled
        /// Listed, and switched off.
        case notEnabled
        /// Working: a copied file appears at once and its bytes wait.
        case enabled
    }

    private(set) var state: State = .notEnabled
    private(set) var detail = "Checking…"

    func refresh() {
        Task { await reload() }
    }

    /// Internal so the extension-status intent can await one pass; the view
    /// keeps using ``refresh()``.
    func reload() async {
        let modules = (try? await FSClient.shared.installedExtensions) ?? []
        guard let mine = modules.first(where: {
            $0.bundleIdentifier == CrateDriveWire.moduleIdentifier
        }) else {
            state = .notInstalled
            detail = "macOS has not registered the drive. Reinstall Serval."
            return
        }
        guard mine.isEnabled else {
            state = .notEnabled
            detail = "Turn on Serval Crate under File System Extensions."
            return
        }
        state = .enabled
        detail = "Ready. Files transfer when pasted."
        await CrateDrive.shared.refreshAvailability()
    }

    /// Opens General, Login Items & Extensions, File System Extensions.
    func openSystemSettings() {
        if !FSClient.shared.openFileSystemExtensionsSettings() {
            guard let url = URL(string:
                "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
            NSWorkspace.shared.open(url)
        }
    }
}

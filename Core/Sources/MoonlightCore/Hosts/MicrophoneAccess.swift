import AVFoundation
import Foundation

/// Whether macOS will let this app record, and asking for the grant.
///
/// The same shape as ``LocalNetworkAccess``: a small enum, a one-shot async
/// check that never polls, and a deep link to the pane holding the switch so an
/// error can offer a button rather than directions.
///
/// ### Three gates, three different failures
///
/// A sandboxed app needs all of `com.apple.security.device.audio-input` in the
/// entitlements, `NSMicrophoneUsageDescription` in the built Info.plist, and a
/// run-time TCC grant. Only the last one is what this type is about, and only
/// the last one can change while the app is installed. The other two fail
/// differently and much less politely: without the entitlement the sandbox
/// denies before TCC is consulted and the input node produces silence, and
/// without the usage string the process is terminated the moment it touches the
/// input node. Neither is recoverable at run time, which is why both are build
/// settings and not checks.
public enum MicrophoneAccess: Sendable {
    /// Recording is allowed.
    case allowed
    /// The user has not been asked yet. Asking is what ``request()`` does.
    case undetermined
    /// macOS is refusing this app the microphone. Only the user can change it,
    /// in System Settings.
    case denied

    /// What macOS currently thinks, without prompting.
    ///
    /// Safe to call at any time, including before a stream: reading the status
    /// does not instantiate the input HAL and does not show the user anything.
    public static func current() -> MicrophoneAccess {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .allowed
        case .notDetermined: .undetermined
        // `.restricted` is a managed device where the user cannot grant it
        // even in Settings. It is a denial from the app's point of view, and
        // splitting it out would only add a case nothing could act on.
        case .denied, .restricted: .denied
        @unknown default: .denied
        }
    }

    /// Asks, showing the system prompt if the user has not been asked before.
    ///
    /// Returns the resulting state. Calling this when the answer is already
    /// known returns it without showing anything, so it is safe to call on
    /// every microphone start rather than tracking whether it has run.
    public static func request() async -> MicrophoneAccess {
        let status = current()
        guard status == .undetermined else { return status }
        return await AVCaptureDevice.requestAccess(for: .audio) ? .allowed : .denied
    }

    /// The System Settings pane holding the switch.
    public static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
}

import Foundation
import MoonlightCore

/// The launch hook for ``ServalLog``.
///
/// This lives in the app target rather than beside the rest of ``ServalLog`` in
/// `MoonlightCore` for one reason: it prunes session files through
/// ``StreamDiagnostics``, which is an app-target type the framework cannot see.
/// The facade moved; the hook could not follow it.
extension ServalLog {
    /// Call once, early, at app launch. Truncates the app log for this run and
    /// deletes all but the newest few session files.
    @MainActor
    static func onLaunch() {
        startAppLog()
        StreamDiagnostics.cleanUpOldFiles()
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        event(.launched, "Serval \(version) (\(build))")
        // Decided in `ServalMain.main()`, before this log was open.
        event(.launched, UnsyncedEvents.launchLine)
    }
}

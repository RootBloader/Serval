import Foundation

/// The identifiers the app, the launchd plist, and SMAppService all key off, in
/// one place so they cannot drift apart.
///
/// `machServiceName` is the name the helper's `NSXPCListener` publishes and the
/// name the app looks up; it must match the `MachServices` key in the embedded
/// plist. `daemonPlistName` is the plist's basename under
/// `Contents/Library/LaunchDaemons`, which is exactly what `SMAppService.daemon`
/// is handed. The label inside the plist matches too, so one string identifies
/// the daemon everywhere it is named.
enum WiFiFastlane {
    /// launchd label, mach service name, and plist basename all derive from this.
    static let label = "com.rootbloader.serval.WiFiFastlane"
    static let machServiceName = label
    static let daemonPlistName = label + ".plist"
}

/// What the sandboxed app asks the root helper to do over XPC.
///
/// The helper runs as root, so it can call `/sbin/ifconfig awdl0 down` to free
/// the Wi-Fi radio for a stream and `up` to hand it back. Two calls, both
/// reporting whether ifconfig exited cleanly. Compiled into both the app (the
/// client) and the helper (the listener) from this one file, which is the
/// contract between them.
///
/// The reply blocks are `@Sendable`: XPC invokes them on a private queue, not
/// on whichever actor made the call, so nothing they capture may assume the
/// caller's isolation.
@objc protocol WiFiFastlaneProtocol {
    /// Bring `awdl0` down. Replies `true` when ifconfig exited 0.
    nonisolated func suppress(reply: @escaping @Sendable (Bool) -> Void)
    /// Bring `awdl0` back up. Replies `true` when ifconfig exited 0.
    nonisolated func restore(reply: @escaping @Sendable (Bool) -> Void)
    /// Reply `true`, touching nothing.
    ///
    /// The Extensions tab needs to know whether the helper actually answers,
    /// and neither of the other two calls can be asked that question: one takes
    /// the radio away from AirDrop and the other hands it back. This exists so
    /// the status can be measured instead of inferred from
    /// `SMAppService.Status`, which reports only that a registration exists.
    /// A daemon launchd refuses to spawn still reads `.enabled` there.
    nonisolated func ping(reply: @escaping @Sendable (Bool) -> Void)
}

import AppKit
import DiskArbitration
import FSKit
import Foundation
import MoonlightCore

/// Puts files copied on Windows on this Mac's clipboard, without moving a byte
/// until somebody pastes.
///
/// ### How
///
/// A copy from the PC becomes a folder on the Crate drive, a hidden FSKit
/// volume at `/Volumes/Serval Crate`, and the clipboard gets ordinary file URLs
/// inside it. Pasting in Finder is then an ordinary copy from one disk to
/// another. Finder reads each file in pieces, the drive asks Serval for each
/// piece (``CrateDriveServer``), and Serval fetches it from the PC as it is
/// asked for. Finder's copy window shows the real transfer: its bar, its speed,
/// its time remaining.
///
/// This replaced a File Provider domain. That gave the same URLs, but Finder
/// materialises a File Provider file whole before its copy begins, so the copy
/// window said "Preparing to copy" for the entire transfer, and the domain kept
/// placeholders on disk that outlived the stream and blocked later copies with
/// the same names.
///
/// ### Nothing survives a force quit
///
/// The list of what is on offer lives only in this process. The drive mirrors
/// it only while it can reach this process, so a Serval that is force-quit
/// leaves an empty drive behind, and nothing is ever written to disk. At the
/// next launch ``launch()`` removes the stale socket and unmounts any drive an
/// earlier run left mounted (it may belong to an older build of the
/// extension).
@MainActor
final class CrateDrive: CrateFileOffering {
    static let shared = CrateDrive()

    /// How many copies stay on the drive: the one on the clipboard, and the one
    /// before it, so a paste already under way survives somebody copying
    /// something else.
    private static let rememberedCopies = 2

    private let server = CrateDriveServer()
    /// Where the drive is mounted, once this run has mounted or adopted it.
    private var mountURL: URL?
    /// Failed mounts this launch; the first is logged in full.
    private var mountFailures = 0
    /// The mount in progress, so an offer and a stream start that both need
    /// the drive share one attempt.
    private var mounting: Task<URL?, Never>?
    /// Launch's cleanup of an earlier run's mount. A stream that starts at once
    /// waits for it, so the cleanup cannot unmount the drive that stream just
    /// mounted.
    private var launchCleanup: Task<Void, Never>?
    private var armGeneration = 0
    private var armed = false

    /// Whether the drive extension is installed and switched on.
    ///
    /// Read from FSKit, which is the only authority on it: the switch lives in
    /// System Settings, under File System Extensions.
    private(set) var isEnabled = false

    /// Whether files can reach the clipboard right now. Cached, because the
    /// pasteboard sampler asks synchronously.
    var isAvailable: Bool { isEnabled && server.isListening }

    // MARK: - Launch and quit

    /// Everything the drive needs at launch, and the cleanup of anything an
    /// earlier run left behind.
    func launch() {
        server.start()
        launchCleanup = Task {
            await releaseLeftoverMounts()
        }
        Task {
            // Asked again for a few seconds if the answer is no. The first
            // launch after an install asks within a second of macOS
            // registering the new extension, and FSKit can answer "off" for a
            // module that is on.
            for delay in [0, 1, 2, 4, 8] {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                await refreshAvailability()
                if isEnabled { break }
            }
        }
    }

    /// At quit. Best effort, because a force quit skips it entirely and the
    /// next launch covers that case.
    func shutdown() {
        server.stop()
        if let mountURL {
            Self.unmount(mountURL)
        }
        mountURL = nil
    }

    /// Re-reads whether the extension is switched on.
    func refreshAvailability() async {
        let enabled = await Self.moduleIsEnabled()
        if enabled != isEnabled {
            ServalLog.event(.crate,
                            "Crate drive is now \(enabled ? "enabled" : "disabled"); "
                            + "the clipboard carries \(enabled ? "files and text" : "text only")")
        }
        isEnabled = enabled
    }

    static func moduleIsEnabled() async -> Bool {
        guard let modules = try? await FSClient.shared.installedExtensions else { return false }
        return modules.contains {
            $0.bundleIdentifier == CrateDriveWire.moduleIdentifier && $0.isEnabled
        }
    }

    // MARK: - A stream

    /// Arms the drive for a stream. The token lets only that stream disarm it:
    /// a teardown from a controller that never armed, or from a connect attempt
    /// that failed, must not take a later stream's copies with it.
    @discardableResult
    func start(crate: CrateTransfer) -> Int {
        armGeneration &+= 1
        armed = true
        server.setEngine(crate)
        ServalLog.event(.crate, "Caracal Crate armed for this stream")
        Task {
            await refreshAvailability()
            // Mounted now rather than at the first copy, so that copy has
            // nothing to wait for.
            if isAvailable, let mount = await ensureMounted() {
                Self.askForNetworkVolumeAccess(at: mount)
            }
        }
        return armGeneration
    }

    /// macOS counts the drive as a network volume and asks before an app first
    /// reads one, and asks again after a build whose signature the saved answer
    /// does not cover replaces the app. Unprompted, that first read is the
    /// first copy from the PC, which then sits behind the question. Read here,
    /// so it comes as the stream starts. Detached, because the read waits for
    /// the answer.
    private nonisolated static func askForNetworkVolumeAccess(at mount: URL) {
        Task.detached(priority: .utility) {
            _ = try? FileManager.default.contentsOfDirectory(atPath: mount.path)
        }
    }

    /// Disarms, but only for the stream that armed it. Everything on offer
    /// goes with the stream: its bytes can only ever be fetched through it.
    /// The drive stays mounted, empty, for the next stream.
    func stop(_ token: Int) {
        guard token == armGeneration, armed else {
            ServalLog.event(.crate,
                            "ignored a disarm from an older stream (token \(token), "
                            + "current \(armGeneration))")
            return
        }
        armed = false
        server.setEngine(nil)
        server.clear()
        ServalLog.event(.crate, "Caracal Crate disarmed; the drive is empty")
    }

    // MARK: - Offering a file

    /// Puts a copy on the drive and returns the URLs for the clipboard.
    ///
    /// **No bytes move here.** The URLs are returned only once the first of
    /// them resolves, because a sandboxed app that writes a file URL to the
    /// pasteboard before the file exists leaves an entry no other app can
    /// read. On the drive that is one lookup, answered from memory, so the wait
    /// is a few milliseconds whatever the size of the copy.
    func offer(_ descriptor: CrateFileDescriptor) async -> [URL] {
        let armedFor = armGeneration
        // Asked once more before refusing: the cached answer is only as fresh
        // as the last time something asked.
        if !isAvailable { await refreshAvailability() }
        guard isAvailable else {
            ServalLog.event(.crate, "offer \(descriptor.id): the Crate drive is off")
            return []
        }
        let started = ContinuousClock.now
        guard let mount = await ensureMounted() else { return [] }
        // Mounting can take a while, and the stream may have ended in it. Its
        // `stop` already emptied the drive, so a copy published now would stay
        // on offer with no engine to serve it, and the next stream's engine
        // would be asked for transfer ids it never issued.
        guard armed, armGeneration == armedFor else {
            ServalLog.event(.crate, "offer \(descriptor.id): the stream ended first; not published")
            return []
        }

        let folder = Self.folderName(for: descriptor.id)
        var entries: [CrateDriveWire.Entry] = []
        var transfers: [String] = []
        if descriptor.entries.isEmpty {
            entries.append(.init(path: Self.leafName(descriptor.name), size: descriptor.byteCount,
                                 directory: false))
            transfers.append(descriptor.id)
        } else {
            for entry in descriptor.entries {
                entries.append(.init(path: entry.path, size: entry.byteCount,
                                     directory: entry.isDirectory))
                transfers.append(entry.isDirectory ? "" : entry.transferID)
            }
        }
        let copy = CrateDriveWire.Copy(folder: folder, time: Date().timeIntervalSince1970,
                                       entries: entries)
        server.publish(.init(copy: copy, transfers: transfers), keeping: Self.rememberedCopies)

        let top = entries.map(\.path).filter { !$0.contains("/") }
        let base = mount.appendingPathComponent(folder, isDirectory: true)
        let urls = top.map { base.appendingPathComponent($0) }
        guard let first = urls.first else {
            ServalLog.failure(.crate, "offer \(descriptor.id): nothing at the top level")
            return []
        }
        let visible = await Task.detached(priority: .userInitiated) {
            guard Self.waitForPath(first.path, within: .seconds(3)) else { return false }
            // Read the drive before its URLs go anywhere. macOS counts it as a
            // network volume, and Serval's access to one is recorded the first
            // time Serval reads its contents; a lookup is not a read. Until
            // then the clipboard cannot issue the sandbox extension other apps
            // need, so every file drops off the clipboard, and nothing Serval
            // can see says so. Measured: after
            // `tccutil reset SystemPolicyNetworkVolumes`, the first copy from
            // Windows reached no other app and the next one did, because the
            // failed one had been read in between.
            _ = try? FileManager.default.contentsOfDirectory(atPath: base.path)
            return true
        }.value
        guard visible else {
            ServalLog.failure(.crate,
                              "offer \(descriptor.id): top-level entry did not appear on the drive")
            return []
        }
        ServalLog.event(.crate,
                        "offer \(descriptor.id): \(entries.count) entr(ies), "
                        + "\(urls.count) on the clipboard, in \(Self.milliseconds(since: started)) ms")
        return urls
    }

    /// The copy's folder name: the host's id, which the session log also
    /// uses, and a random suffix. The host restarts its numbering with every
    /// session, and a name the kernel has seen before, even as "not found",
    /// can be answered from its cache instead of by the drive.
    private static func folderName(for id: String) -> String {
        let safe = id.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" }
        let suffix = String(UInt32.random(in: 0 ... UInt32.max), radix: 16)
        return String(safe.prefix(40)) + "-" + suffix
    }

    /// One path component. A name from Windows can hold neither separator, but
    /// a slash would split the path here, so it is replaced rather than trusted.
    private static func leafName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-")
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "Untitled" : cleaned
    }

    private nonisolated static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return Int(elapsed.components.seconds) * 1000
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private nonisolated static func waitForPath(_ path: String, within limit: Duration) -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if access(path, F_OK) == 0 { return true }
            usleep(5_000)
        }
        return access(path, F_OK) == 0
    }

    // MARK: - The mount

    /// The drive's mount point, mounting it if it is not mounted.
    private func ensureMounted() async -> URL? {
        await launchCleanup?.value
        // A drive served by another build's extension cannot read this build's
        // answers. Remounted, so the extension in this bundle serves it.
        if server.takeForeignDriveSeen(), let stale = mountURL ?? Self.driveMounts().first.map({
            URL(fileURLWithPath: $0.path, isDirectory: true)
        }) {
            ServalLog.event(.crate, "remounting a Crate drive left by another build")
            _ = await Task.detached(priority: .userInitiated) { Self.unmount(stale) }.value
            mountURL = nil
        }
        if let mountURL, Self.isMounted(at: mountURL.path) { return mountURL }
        mountURL = nil
        if let mounting { return await mounting.value }
        let task = Task { await self.mount() }
        mounting = task
        let url = await task.value
        mounting = nil
        mountURL = url
        return url
    }

    private func mount() async -> URL? {
        // One this run did not mount may still be there: adopted if it answers,
        // released if it does not.
        for existing in Self.driveMounts() {
            // Off the main actor: `stat` and a directory read on a drive whose
            // extension has stopped answering block until the kernel gives up.
            var healthy = false
            if existing.path == Self.canonicalMountPath {
                let path = existing.path
                healthy = await Task.detached(priority: .userInitiated) {
                    Self.isHealthy(path)
                }.value
            }
            if healthy {
                ServalLog.event(.crate, "Crate drive already mounted; using it")
                return URL(fileURLWithPath: existing.path, isDirectory: true)
            }
            let stale = URL(fileURLWithPath: existing.path, isDirectory: true)
            _ = await Task.detached(priority: .userInitiated) { Self.unmount(stale) }.value
        }
        let started = ContinuousClock.now
        do {
            let url = try await FSClient.shared.mountSingleVolume(
                resource: FSGenericURLResource(url: CrateDriveWire.resourceURL),
                bundleID: CrateDriveWire.moduleIdentifier,
                options: ["-o", "nobrowse"])
            ServalLog.event(.crate,
                            "Crate drive mounted at \(url.path) in \(Self.milliseconds(since: started)) ms")
            if url.path != Self.canonicalMountPath {
                // The sandbox exception names exactly one path, so a URL here is
                // one only Finder can read. Something else holds the name.
                ServalLog.failure(.crate,
                                  "Crate drive mounted at \(url.path), not \(Self.canonicalMountPath); "
                                  + "another volume has that name, and pastes into sandboxed apps will fail")
            }
            return url
        } catch {
            // In full once per launch, then one short line per stream: a drive
            // that won't mount fails the same way on every stream after.
            mountFailures += 1
            let elapsed = Self.milliseconds(since: started)
            if mountFailures == 1 {
                let enabled = await Self.moduleIsEnabled()
                ServalLog.failure(.crate,
                                  "Crate drive would not mount after \(elapsed) ms: \(Self.describe(error)); "
                                  + "module \(CrateDriveWire.moduleIdentifier) enabled=\(enabled)")
            } else {
                ServalLog.failure(.crate,
                                  "Crate drive still won't mount (attempt \(mountFailures)): "
                                  + "\((error as NSError).domain) \((error as NSError).code)")
            }
            return nil
        }
    }

    /// Domain, code and message, then each underlying error the same way.
    /// `localizedDescription` alone gave "extensionKit.errorDomain error 2" and
    /// dropped the RunningBoard error under it.
    private nonisolated static func describe(_ error: any Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        while let nsError = current, parts.count < 4 {
            parts.append("\(nsError.domain) \(nsError.code) \"\(nsError.localizedDescription)\"")
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " <- ")
    }

    /// Deals with whatever an earlier run left mounted.
    ///
    /// A drive at the usual path that still answers is kept: that is what a
    /// force quit leaves, and its extension is this bundle's. One that does not
    /// answer, which is what replacing the app under a mounted drive produces,
    /// or one at any other path, is unmounted, by force if it has to be. It is
    /// read-only and holds nothing, so forcing it can lose nothing.
    private func releaseLeftoverMounts() async {
        // Off the main thread: a forced unmount can take seconds.
        await Task.detached(priority: .utility) {
            for existing in Self.driveMounts() {
                let healthy = existing.path == Self.canonicalMountPath && Self.isHealthy(existing.path)
                if healthy {
                    ServalLog.event(.crate,
                                    "Crate drive left mounted by an earlier run answers; keeping it")
                    continue
                }
                let released = Self.unmount(URL(fileURLWithPath: existing.path, isDirectory: true))
                ServalLog.event(.crate,
                                "Crate drive left mounted at \(existing.path) by an earlier run does not answer: "
                                + (released ? "unmounted" : "could not be unmounted"))
            }
        }.value
    }

    nonisolated static let canonicalMountPath = "/Volumes/" + CrateDriveWire.volumeName

    private nonisolated static func driveMounts() -> [(path: String, from: String)] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        var found: [(String, String)] = []
        for index in 0 ..< Int(count) {
            var entry = buffer[index]
            let type = withUnsafeBytes(of: &entry.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            guard type == CrateDriveWire.shortName else { continue }
            let path = withUnsafeBytes(of: &entry.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let from = withUnsafeBytes(of: &entry.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            found.append((path, from))
        }
        return found
    }

    private nonisolated static func isMounted(at path: String) -> Bool {
        driveMounts().contains { $0.path == path }
    }

    /// Whether the mount answers. A drive whose extension was replaced while it
    /// was mounted answers `ESTALE` to everything.
    private nonisolated static func isHealthy(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0 else { return false }
        return (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil
    }

    /// Unmounts the drive: the ordinary way first, and by force if something
    /// holds it busy (`-47`, measured at launch after a relaunch). Nothing on
    /// the drive can be lost, because nothing is written to it.
    @discardableResult
    private nonisolated static func unmount(_ url: URL) -> Bool {
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: url)
            return true
        } catch {
            ServalLog.event(.crate,
                            "Crate drive at \(url.path) did not unmount (\((error as NSError).code)); forcing it")
        }
        let forced = forceUnmount(url)
        if !forced {
            ServalLog.failure(.crate, "Crate drive at \(url.path) would not unmount even by force")
        }
        return forced
    }

    /// Disk Arbitration's forced unmount, waited on for at most five seconds.
    private nonisolated static func forceUnmount(_ url: URL) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else {
            return false
        }
        let queue = DispatchQueue(label: "com.rootbloader.serval.crate-unmount")
        DASessionSetDispatchQueue(session, queue)
        defer { DASessionSetDispatchQueue(session, nil) }
        let outcome = UnmountOutcome()
        let context = Unmanaged.passRetained(outcome).toOpaque()
        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionForce), { _, dissenter, context in
            guard let context else { return }
            let outcome = Unmanaged<UnmountOutcome>.fromOpaque(context).takeRetainedValue()
            outcome.succeeded = dissenter == nil
            outcome.done.signal()
        }, context)
        guard outcome.done.wait(timeout: .now() + 5) == .success else { return false }
        return outcome.succeeded
    }

    private nonisolated final class UnmountOutcome: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var succeeded = false
    }
}

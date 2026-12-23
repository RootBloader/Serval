import Darwin
import Foundation

/// Which filesystem the drive under a path uses, for the check jumpstart
/// runs before writing: the only formats both macOS and Windows
/// write natively are exFAT and FAT32, so a Mac-only or Windows-only volume
/// is refused with a reason instead of failing at the write or, worse,
/// writing a file the host can never read.
public enum JumpstartVolume {
    /// One mounted filesystem, as the kernel reports it.
    public struct Mount: Sendable, Equatable {
        /// Mount point path, e.g. "/Volumes/STICK".
        public var point: String
        /// statfs's `f_fstypename`: "apfs", "hfs", "exfat", "msdos", "ntfs".
        public var filesystemType: String

        public init(point: String, filesystemType: String) {
            self.point = point
            self.filesystemType = filesystemType
        }
    }

    /// The mount holding `path`. Asks statfs directly first; when the
    /// sandbox refuses that (the save panel's grant covers the chosen file,
    /// not always its ancestors), falls back to the mount table, which needs
    /// no path permission at all.
    public static func mount(forPath path: String) -> Mount? {
        var fs = statfs()
        if statfs(path, &fs) == 0 {
            return Mount(from: fs)
        }
        return bestMatch(forPath: path, in: mountTable())
    }

    /// Longest-prefix match of `path` against the mount points, the same
    /// resolution the kernel does. Pure, for tests.
    static func bestMatch(forPath path: String, in mounts: [Mount]) -> Mount? {
        mounts
            .filter { path == $0.point || $0.point == "/" || path.hasPrefix($0.point + "/") }
            .max { $0.point.count < $1.point.count }
    }

    /// Every mounted filesystem, from getmntinfo.
    static func mountTable() -> [Mount] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        guard count > 0, let list else { return [] }
        defer { free(list) }
        return (0..<Int(count)).map { Mount(from: list[$0]) }
    }
}

private extension JumpstartVolume.Mount {
    init(from fs: statfs) {
        self.init(point: Self.fixedCString(fs.f_mntonname),
                  filesystemType: Self.fixedCString(fs.f_fstypename))
    }

    /// A statfs fixed-size char array field as a String, stopping at NUL.
    static func fixedCString<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}

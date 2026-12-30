import Foundation

/// The contract between Serval and the Crate drive, compiled into both.
///
/// ### The split
///
/// The drive is an FSKit volume, hidden from Finder's sidebar, that holds the
/// files the PC has on its clipboard. Serval knows what those files are and
/// how to reach the PC; the extension knows how to look like a filesystem.
/// Neither stores anything: the list of files lives in Serval's memory and the
/// extension mirrors it only while it can reach Serval.
///
/// ### The connection
///
/// A Unix socket in the shared app-group container, one connection per request.
/// A list or a read is answered and then closed. A watch stays open for as long
/// as Serval runs, and the drive goes away when it closes:
///
/// | Request | Carries | Answer |
/// | --- | --- | --- |
/// | list | the generation the drive already has | "unchanged", or the whole list as JSON |
/// | read | copy folder, entry index, offset, length | the bytes, or an errno |
/// | watch | nothing | ``ok``, then nothing until Serval ends |
///
/// Every request starts with ``magic``. A drive left mounted by an older build
/// sends a different one, and Serval answers by remounting rather than guessing
/// at what the older side meant.
nonisolated enum CrateDriveWire {
    /// "SCD2": Serval Crate Drive, protocol 2. Protocol 1 was the File Provider.
    static let magic: UInt32 = 0x5343_4432

    static let listOperation: UInt8 = 1
    static let readOperation: UInt8 = 2
    /// Serval 1.13.2 and older close this one without an answer.
    static let watchOperation: UInt8 = 3

    /// List answers.
    static let unchanged: UInt8 = 0
    static let manifest: UInt8 = 1

    /// The one byte a read answers with before its bytes, and all a watch
    /// answers with. Zero is success; anything else is an errno the drive hands
    /// to the kernel.
    static let ok: UInt8 = 0

    /// Bigger than any read the kernel issues, and the most one request moves.
    static let maxReadBytes = 16 << 20

    /// The bundle identifier FSKit knows the module by.
    static let moduleIdentifier = "com.rootbloader.serval.CrateFS"
    /// The name the volume mounts under: `/Volumes/Serval Crate`. Serval's
    /// sandbox has a read-only exception for exactly this path, which is what
    /// lets a URL on the pasteboard reach Finder and every other app.
    static let volumeName = "Serval Crate"
    /// The filesystem type FSKit reports for the mount, from `FSShortName`.
    static let shortName = "servalcrate"
    /// What gets mounted. The URL means nothing beyond picking this module.
    static let resourceURL = URL(string: "servalcrate://serval")!

    /// The app group both processes belong to, as the build wrote it into each
    /// Info.plist. Nil in a build signed without a team, which cannot have the
    /// drive at all.
    static var appGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "ServalAppGroup") as? String,
              !group.hasPrefix("."), group.contains("group.") else { return nil }
        return group
    }

    /// The socket, or nil if there is no container or its path is longer than
    /// `sun_path` holds. A user name long enough to hit that is logged by the
    /// side that finds it.
    static var socketPath: String? {
        guard let group = appGroup,
              let container = FileManager.default
                  .containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        let path = container.appendingPathComponent("crate-drive.sock").path
        return path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) ? path : nil
    }

    /// One copy from the PC, as the drive shows it: a folder named `folder` at
    /// the root of the volume, holding `entries` at their relative paths.
    struct Copy: Codable, Sendable, Equatable {
        var folder: String
        /// Seconds since 1970, shown as every entry's dates.
        var time: Double
        var entries: [Entry]
    }

    struct Entry: Codable, Sendable, Equatable {
        var path: String
        var size: UInt64
        var directory: Bool

        enum CodingKeys: String, CodingKey {
            case path = "p"
            case size = "s"
            case directory = "d"
        }
    }

    struct Manifest: Codable, Sendable {
        var copies: [Copy]
    }

    // MARK: - Framing

    /// Writes all of `bytes` or fails.
    static func send(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return bytes.isEmpty }
        var sent = 0
        while sent < bytes.count {
            let wrote = write(fd, base.advanced(by: sent), bytes.count - sent)
            if wrote < 0 {
                if errno == EINTR { continue }
                return false
            }
            if wrote == 0 { return false }
            sent += wrote
        }
        return true
    }

    static func send(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { send(fd, $0) }
    }

    /// Reads exactly `count` bytes into `into`, or fails.
    static func receive(_ fd: Int32, into: UnsafeMutableRawPointer, count: Int) -> Bool {
        var got = 0
        while got < count {
            let read = Darwin.read(fd, into.advanced(by: got), count - got)
            if read < 0 {
                if errno == EINTR { continue }
                return false
            }
            if read == 0 { return false }
            got += read
        }
        return true
    }

    static func receive(_ fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return count == 0 }
            return receive(fd, into: base, count: count)
        }
        return ok ? data : nil
    }

    static func receiveInteger<T: FixedWidthInteger>(_ fd: Int32, as: T.Type) -> T? {
        var value: T = 0
        let ok = withUnsafeMutableBytes(of: &value) { raw in
            receive(fd, into: raw.baseAddress!, count: MemoryLayout<T>.size)
        }
        return ok ? T(littleEndian: value) : nil
    }

    static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    /// Applies the timeouts and the no-SIGPIPE flag every connection needs. A
    /// peer that went away must fail a write, not kill the process.
    static func configure(_ fd: Int32, receiveTimeout: Int, sendTimeout: Int) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var receive = timeval(tv_sec: receiveTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receive, socklen_t(MemoryLayout<timeval>.size))
        var send = timeval(tv_sec: sendTimeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Fills a `sockaddr_un` for `path`. The caller has already checked the
    /// length through ``socketPath``.
    static func address(for path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let bytes = Array(path.utf8.prefix(capacity - 1))
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }
}

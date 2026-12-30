import Foundation

/// The drive's end of the connection to Serval.
///
/// One short-lived connection per request, and one that stays open to notice
/// Serval ending (``exitWithServal()``). A Unix socket connects in
/// microseconds, and a connection that carries exactly one request cannot be
/// left half-read by a timeout or confused by two readers, which is worth more
/// here than the handful of syscalls it costs.
enum CrateDriveLink {
    enum ListAnswer {
        case unchanged
        case manifest(generation: UInt64, copies: [CrateDriveWire.Copy])
        /// Serval is not running, or is not the build this drive belongs to.
        case unreachable
    }

    /// How long a read may wait for its bytes. Serval gives up on a stalled
    /// range well before this and answers with an error; this is only the
    /// backstop for a Serval that stopped answering altogether.
    private static let readTimeoutSeconds = 150

    static func list(knownGeneration: UInt64) -> ListAnswer {
        guard let fd = connect(receiveTimeout: 10) else { return .unreachable }
        defer { close(fd) }
        var request = Data()
        CrateDriveWire.append(CrateDriveWire.magic, to: &request)
        request.append(CrateDriveWire.listOperation)
        CrateDriveWire.append(knownGeneration, to: &request)
        guard CrateDriveWire.send(fd, request),
              let status = CrateDriveWire.receiveInteger(fd, as: UInt8.self) else {
            return .unreachable
        }
        switch status {
        case CrateDriveWire.unchanged:
            return .unchanged
        case CrateDriveWire.manifest:
            guard let generation = CrateDriveWire.receiveInteger(fd, as: UInt64.self),
                  let length = CrateDriveWire.receiveInteger(fd, as: UInt32.self),
                  let body = CrateDriveWire.receive(fd, count: Int(length)),
                  let manifest = try? JSONDecoder().decode(CrateDriveWire.Manifest.self, from: body) else {
                ExtensionLog.say("list: Serval's answer could not be read")
                return .unreachable
            }
            return .manifest(generation: generation, copies: manifest.copies)
        default:
            ExtensionLog.say("list: Serval refused with \(status)")
            return .unreachable
        }
    }

    /// Reads up to `length` bytes of one entry into `buffer`.
    ///
    /// - Returns: the number of bytes placed, or an errno for the kernel.
    static func read(folder: String, entry: Int, offset: UInt64, length: Int,
                     into buffer: UnsafeMutableRawBufferPointer) -> Result<Int, POSIXError> {
        guard let fd = connect(receiveTimeout: readTimeoutSeconds) else { return .failure(POSIXError(.EIO)) }
        defer { close(fd) }
        let folderBytes = Data(folder.utf8)
        var request = Data()
        CrateDriveWire.append(CrateDriveWire.magic, to: &request)
        request.append(CrateDriveWire.readOperation)
        CrateDriveWire.append(UInt16(folderBytes.count), to: &request)
        request.append(folderBytes)
        CrateDriveWire.append(UInt32(entry), to: &request)
        CrateDriveWire.append(offset, to: &request)
        CrateDriveWire.append(UInt32(min(length, CrateDriveWire.maxReadBytes)), to: &request)
        guard CrateDriveWire.send(fd, request),
              let status = CrateDriveWire.receiveInteger(fd, as: UInt8.self) else {
            return .failure(POSIXError(.EIO))
        }
        guard status == CrateDriveWire.ok else {
            return .failure(POSIXError(POSIXErrorCode(rawValue: Int32(status)) ?? .EIO))
        }
        guard let count = CrateDriveWire.receiveInteger(fd, as: UInt32.self),
              Int(count) <= buffer.count, let base = buffer.baseAddress else {
            return .failure(POSIXError(.EIO))
        }
        guard CrateDriveWire.receive(fd, into: base, count: Int(count)) else {
            return .failure(POSIXError(.EIO))
        }
        return .success(Int(count))
    }

    /// Ends this process when Serval ends, which unmounts the drive.
    ///
    /// macOS unmounts a drive whose extension has exited. Serval can't unmount
    /// it: the sandbox refuses it the right (`system.volume.network.unmount`),
    /// forced or not. The kernel closes the connection however Serval ends, so
    /// this covers a crash and a force quit as well as a quit.
    static func exitWithServal() { _ = watcher }

    /// One per process, however often the drive is mounted.
    private static let watcher: Void = {
        let thread = Thread { watch() }
        thread.name = "Serval watch"
        thread.start()
    }()

    private static func watch() {
        guard CrateDriveWire.socketPath != nil else {
            ExtensionLog.say("watch: no socket path; the drive stays when Serval quits")
            return
        }
        var request = Data()
        CrateDriveWire.append(CrateDriveWire.magic, to: &request)
        request.append(CrateDriveWire.watchOperation)
        var unreachable = 0
        var refused = 0
        while unreachable < 5, refused < 5 {
            // No receive timeout: the wait below lasts as long as Serval does.
            if let fd = connect(receiveTimeout: 0) {
                if CrateDriveWire.send(fd, request),
                   CrateDriveWire.receiveInteger(fd, as: UInt8.self) == CrateDriveWire.ok {
                    // Serval sends nothing more, so this returns when it closes.
                    _ = CrateDriveWire.receiveInteger(fd, as: UInt8.self)
                    leave("Serval closed the connection")
                }
                close(fd)
                refused += 1
            } else {
                unreachable += 1
            }
            usleep(200_000)
        }
        guard refused < 5 else {
            ExtensionLog.say("watch: this Serval doesn't answer it; the drive stays when Serval quits")
            return
        }
        leave("Serval can't be reached")
    }

    private static func leave(_ reason: String) -> Never {
        ExtensionLog.say("\(reason); exiting so macOS unmounts the drive")
        ExtensionLog.flush()
        // Not `exit`: FSKit's threads are still running, and the exit handlers
        // would tear down what they use.
        _exit(EXIT_SUCCESS)
    }

    private static func connect(receiveTimeout: Int) -> Int32? {
        guard let path = CrateDriveWire.socketPath else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        CrateDriveWire.configure(fd, receiveTimeout: receiveTimeout, sendTimeout: 10)
        var address = CrateDriveWire.address(for: path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        return fd
    }
}

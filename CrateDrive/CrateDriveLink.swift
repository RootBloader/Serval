import Foundation

/// The drive's end of the connection to Serval.
///
/// One short-lived connection per request. A Unix socket connects in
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

import Foundation

/// A copied file, held open from the moment it is declared until Windows asks
/// for it — or until the next copy replaces it.
///
/// ### Why a descriptor and not a path
///
/// A lazy paste puts an arbitrary amount of time between the copy and the read.
/// Somebody presses Command-C, works for ten minutes, and *then* pastes in the
/// Windows session. Three things can happen to a path in that time, and all
/// three are ordinary:
///
/// - **The file moves, is renamed, or is deleted.** A path resolves to whatever
///   is there now, which may be nothing, or may be a different file with the
///   same name. A descriptor is bound to the file that was copied.
/// - **The sandbox stops allowing it.** Serval is sandboxed and holds only
///   `files.user-selected.read-write`. Reading a file URL from the pasteboard is
///   what grants access to it, and that grant is not something to lean on ten
///   minutes and one app relaunch later. An open descriptor needs no grant: the
///   check happened at `open`.
/// - **The volume goes away.** A path on an ejected disk fails at read time with
///   an error that arrives long after the person could have done anything about
///   it.
///
/// Opening at copy time turns all of that into one failure at one moment, and
/// the file that gets pasted is the file that was copied.
///
/// ### What it costs
///
/// One descriptor, and — if the file is deleted while held — its blocks stay
/// allocated until the handle closes. That is bounded: exactly one file is held
/// at a time, because each copy replaces the last, and everything is released
/// when the stream ends.
public struct CrateHeldFile: Sendable {
    /// Open read-only. Every read against it is positional, so nothing here
    /// depends on or disturbs a shared file offset.
    public let descriptor: Int32
    public let byteCount: UInt64
    /// The name at the moment of the copy, which is the name Windows was told.
    public let name: String

    public init(descriptor: Int32, byteCount: UInt64, name: String) {
        self.descriptor = descriptor
        self.byteCount = byteCount
        self.name = name
    }

    /// Opens a file and measures it, in that order.
    ///
    /// The size comes from `fstat` on the open descriptor rather than from the
    /// path, so it describes the same file the reads will see.
    public static func hold(fileAt url: URL) throws -> CrateHeldFile {
        // `O_NONBLOCK` so a named pipe on the pasteboard fails the type check
        // below instead of blocking the open until something writes to it.
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else {
            ServalLog.failure(.crate,
                              "could not hold copied file open: "
                              + "errno \(errno) \(String(cString: strerror(errno)))")
            throw CrateError.transportFailed
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw CrateError.transportFailed
        }
        clearNonBlocking(descriptor)
        return CrateHeldFile(descriptor: descriptor,
                             byteCount: UInt64(max(0, info.st_size)),
                             name: url.lastPathComponent)
    }

    /// Takes `O_NONBLOCK` back off once a descriptor is known to be a regular
    /// file. open(2) says the flag makes every later read on the descriptor
    /// non-blocking too, and a file on a network volume or in iCloud Drive
    /// should read exactly as it did before the flag was added. `dup` shares
    /// the flag, so this also covers ``duplicate()``.
    static func clearNonBlocking(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
    }

    /// A second descriptor onto the same file, with its own lifetime.
    ///
    /// A transfer takes one of these rather than borrowing the copy's. The two
    /// were shared, and a copy made while a paste was still sending closed the
    /// descriptor that paste was reading from — which is worse than an error:
    /// a closed descriptor number is immediately reusable, so the reads that
    /// followed could land on whatever the process opened next and send *that*
    /// file's bytes instead. `dup` costs nothing and removes the coupling.
    public func duplicate() throws -> CrateHeldFile {
        let copy = dup(descriptor)
        guard copy >= 0 else {
            ServalLog.failure(.crate,
                              "could not duplicate held file handle: "
                              + "errno \(errno) \(String(cString: strerror(errno)))")
            throw CrateError.transportFailed
        }
        return CrateHeldFile(descriptor: copy, byteCount: byteCount, name: name)
    }

    /// Lets the file go. Once per descriptor: a second `close` on the same
    /// number can close a file another thread was handed in between, so a
    /// caller that has released a value drops it.
    public func release() {
        close(descriptor)
    }
}

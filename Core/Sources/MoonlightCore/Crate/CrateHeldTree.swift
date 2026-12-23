import Foundation

/// A copied folder, held open from the moment it is declared until Windows has
/// finished asking for it.
///
/// ### Why not a descriptor per file
///
/// ``CrateHeldFile`` exists because a path is not a file: minutes pass between a
/// copy and its paste, and in that time a path can name something else, or
/// nothing. A folder needs the same guarantee and cannot have it the same way —
/// a ten-thousand-file tree cannot hold ten thousand descriptors.
///
/// So it holds **one**, on the directory, and opens entries with `openat`
/// relative to it. Replacing the folder's *path* then cannot redirect anything:
/// the descriptor is bound to the directory that was copied, whatever its name
/// becomes.
///
/// ### What that does not cover, and what does
///
/// `openat` resolves each component of a relative path normally, so a symlink
/// planted *inside* the tree after enumeration could still redirect a read
/// outward. macOS has no `RESOLVE_BENEATH` to forbid it.
///
/// So enumeration records each file's device and inode, and ``openEntry(_:)`` checks
/// what it actually opened against them. A file swapped for something else — a
/// symlink, a different file, a device node — fails that entry instead of
/// sending the wrong bytes under the right name. One entry failing is a case
/// Explorer already handles; sending the contents of `~/.ssh/id_ed25519` under
/// the name `notes.txt` is not.
///
/// Symlinks found *during* enumeration are skipped rather than followed. Windows
/// needs a privilege to create one and a bundle's internal links are the common
/// case, so omitting them with a line in the log beats sending something that
/// cannot be created on the other side.
public struct CrateHeldTree: Sendable {
    /// One thing inside the tree.
    public struct Entry: Sendable {
        /// Relative to the tree's root, `/`-separated. Never absolute and never
        /// containing `..`; the host refuses both, and this never produces them.
        public let path: String
        public let byteCount: UInt64
        public let isDirectory: Bool
        /// What enumeration saw. ``CrateHeldTree/openEntry(_:)`` refuses to read
        /// anything that no longer matches.
        let device: UInt64
        let inode: UInt64
    }

    /// Open on the copied directory, `O_DIRECTORY`. Every entry is opened
    /// relative to this rather than by absolute path.
    public let descriptor: Int32
    /// The folder's name at the moment of the copy, which is the name Windows
    /// was told.
    public let name: String
    /// Parents before children, which is what lets the host create a directory
    /// before anything lands inside it.
    public let entries: [Entry]

    /// The sum of the file entries. Directories contribute nothing.
    public var byteCount: UInt64 {
        entries.reduce(0) { $0 + ($1.isDirectory ? 0 : $1.byteCount) }
    }

    /// Opens a directory and walks it.
    ///
    /// The walk happens once, at copy time, and its result is what gets declared.
    /// Re-walking at paste time would mean the manifest and the files could
    /// disagree, and the manifest is what Explorer has already been shown.
    public static func hold(treeAt url: URL) throws -> CrateHeldTree {
        let root = open(url.path, O_RDONLY | O_DIRECTORY)
        guard root >= 0 else {
            ServalLog.failure(.crate,
                              "could not hold copied folder open: "
                              + "errno \(errno) \(String(cString: strerror(errno)))")
            throw CrateError.transportFailed
        }

        var entries: [Entry] = []
        var skippedLinks = 0
        var skippedSpecial = 0
        // `.skipsHiddenFiles` is deliberately absent: a hidden file inside a
        // folder somebody copied is part of what they copied.
        let walker = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        )
        while let item = walker?.nextObject() as? URL {
            guard entries.count < CrateProtocol.maxEntriesToHost else {
                close(root)
                ServalLog.failure(.crate,
                                  "refused copied folder: more than "
                                  + "\(CrateProtocol.maxEntriesToHost) entries, which is "
                                  + "what Windows takes in one copy")
                throw CrateError.offerRefused
            }
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey,
                                                            .fileSizeKey])
            if values?.isSymbolicLink == true {
                skippedLinks += 1
                // Not descended into either: a link to a directory is still a
                // link, and following it is how a copy escapes its own tree.
                walker?.skipDescendants()
                continue
            }
            guard let relative = Self.relativePath(of: item, under: url) else { continue }

            let isDirectory = values?.isDirectory == true
            // `lstat` rather than `stat`, on the same path the walk produced, so
            // the identity recorded is the entry itself and never a link's
            // target.
            var info = stat()
            guard lstat(item.path, &info) == 0 else { continue }
            // Files and folders only. A named pipe, socket or device node has
            // no bytes to send, and opening a pipe for the paste would wait on
            // a writer. Skipped like a symlink, and said once below.
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR else {
                skippedSpecial += 1
                continue
            }
            entries.append(Entry(path: relative,
                                 byteCount: isDirectory ? 0 : UInt64(max(0, info.st_size)),
                                 isDirectory: isDirectory,
                                 device: UInt64(bitPattern: Int64(info.st_dev)),
                                 inode: info.st_ino))
        }

        if skippedLinks > 0 {
            ServalLog.event(.clipboardSent,
                            "copied folder skipped \(skippedLinks) symlink(s); "
                            + "Windows cannot create them")
        }
        if skippedSpecial > 0 {
            ServalLog.event(.clipboardSent,
                            "copied folder skipped \(skippedSpecial) pipe, socket or device "
                            + "file(s); they hold no bytes to send")
        }
        return CrateHeldTree(descriptor: root, name: url.lastPathComponent, entries: entries)
    }

    /// The tree as the other side should be told about it.
    ///
    /// Paths are relative to **where it will be pasted**, so they carry the
    /// folder's own name: `Project`, then `Project/sub/leaf.txt`. That is the
    /// same convention the other direction uses, and it exists because a
    /// selection of several unrelated items has no shared root for the receiver
    /// to prepend — so the name has to be in the path rather than beside it.
    ///
    /// The folder itself comes first, which is what lets the receiver create it
    /// before anything lands inside.
    public func declaration() -> [(path: String, size: UInt64, isDirectory: Bool)] {
        var declared: [(path: String, size: UInt64, isDirectory: Bool)] = [
            (name, 0, true)
        ]
        declared.append(contentsOf: entries.map {
            ("\(name)/\($0.path)", $0.byteCount, $0.isDirectory)
        })
        return declared
    }

    /// Opens one entry for reading, or refuses.
    ///
    /// Refuses when what is there now is not what enumeration saw. See the type's
    /// own documentation for why that check is the security boundary rather than
    /// a tidiness one.
    public func openEntry(_ entry: Entry) throws -> CrateHeldFile {
        // `O_NOFOLLOW` covers the last component. The identity check below is
        // what covers the rest, because macOS cannot forbid an intermediate
        // symlink outright.
        // `O_NONBLOCK`: if a pipe replaced the file after enumeration, the open
        // must fail the type check below, not wait for a writer.
        let file = openat(descriptor, entry.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else {
            ServalLog.failure(.clipboardSendFailed,
                              "could not open copied folder entry: errno \(errno) "
                              + String(cString: strerror(errno)))
            throw CrateError.transportFailed
        }
        var info = stat()
        guard fstat(file, &info) == 0 else {
            close(file)
            throw CrateError.transportFailed
        }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              UInt64(bitPattern: Int64(info.st_dev)) == entry.device,
              info.st_ino == entry.inode else {
            close(file)
            ServalLog.failure(.clipboardSendFailed,
                              "refused copied folder entry: it is not the file that was copied")
            throw CrateError.refused
        }
        CrateHeldFile.clearNonBlocking(file)
        return CrateHeldFile(descriptor: file,
                             byteCount: UInt64(max(0, info.st_size)),
                             name: entry.path)
    }

    public func release() {
        close(descriptor)
    }

    /// The path of `item` relative to `root`, or nil if it is not under it.
    ///
    /// Compared on the standardised paths rather than by trimming a prefix,
    /// because `/Users/x/f` and `/Users/x//f` name the same file and only one of
    /// them has the prefix.
    private static func relativePath(of item: URL, under root: URL) -> String? {
        let base = root.standardizedFileURL.path
        let full = item.standardizedFileURL.path
        guard full.count > base.count, full.hasPrefix(base) else { return nil }
        var relative = String(full.dropFirst(base.count))
        while relative.hasPrefix("/") { relative.removeFirst() }
        return relative.isEmpty ? nil : relative
    }
}

/// Everything one copy put on the pasteboard, held open.
///
/// A copy is a *selection*, not a file: one file, one folder, or several of
/// either. Modelling that directly collapses what used to be two upload paths
/// into one — a lone file is a selection of one — and it is the only shape that
/// can express "two files and a folder", which is an ordinary thing to select
/// and used to do nothing at all.
///
/// Paths are relative to **where it will be pasted**, so they carry each item's
/// own name. Several roots have no shared prefix for the receiver to prepend, so
/// the name belongs in the path.
public struct CrateHeldSelection: Sendable {
    /// Where a declared entry's bytes come from.
    public enum Source: Sendable {
        /// A top-level file, already open.
        case file(CrateHeldFile)
        /// Something inside a held folder, opened when it is asked for.
        case entry(treeIndex: Int, entry: CrateHeldTree.Entry)
    }

    private let files: [CrateHeldFile]
    private let trees: [CrateHeldTree]
    /// One per declared entry, in declaration order, or nil for a directory —
    /// which has no bytes and is never asked for.
    private let sources: [Source?]
    private let declared: [(path: String, size: UInt64, isDirectory: Bool)]

    /// What the pill and the clipboard item call this.
    public let name: String

    public var byteCount: UInt64 {
        declared.reduce(0) { $0 + ($1.isDirectory ? 0 : $1.size) }
    }

    /// True when this is a lone plain file, which the wire still describes
    /// without a manifest — that shape predates folders and is left untouched.
    public var isSingleFile: Bool {
        files.count == 1 && trees.isEmpty
    }

    /// The one held file, when this is a lone one.
    public var singleFile: CrateHeldFile? { isSingleFile ? files.first : nil }

    public func declaration() -> [(path: String, size: UInt64, isDirectory: Bool)] {
        declared
    }

    /// Opens the bytes for the entry the host asked for, by its position in the
    /// declaration. Nil for a directory, which never has any.
    public func open(declaredAt index: Int) throws -> CrateHeldFile? {
        guard index >= 0, index < sources.count, let source = sources[index] else {
            return nil
        }
        switch source {
        case .file(let held):
            // Its own descriptor, so the transfer's lifetime is not the copy's.
            return try held.duplicate()
        case .entry(let treeIndex, let entry):
            return try trees[treeIndex].openEntry(entry)
        }
    }

    public func release() {
        for file in files { file.release() }
        for tree in trees { tree.release() }
    }

    /// A process on macOS starts with a soft limit of 256 open files, and this
    /// holds one descriptor per top-level file. Selecting 200 files in Finder
    /// would have failed the copy at the limit, and the stream's own sockets
    /// share it. Raised once, to 10240, which is the most `setrlimit` accepts
    /// for `RLIMIT_NOFILE` (`OPEN_MAX`) when the hard limit is unlimited.
    private static let descriptorLimitRaised: Void = {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(limit.rlim_max, 10_240)
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }()

    /// Top-level names that cannot land on one another in a Windows folder.
    ///
    /// Compared the way Windows compares them, ignoring case and Unicode
    /// normalisation. A renamed item also steers clear of every name in the
    /// selection, so `Videos (2).png` is never given to the copy of `Videos.png`
    /// when a file really called `Videos (2).png` was selected too.
    static func distinctNames(_ names: [String]) -> [String] {
        func key(_ name: String) -> String {
            name.precomposedStringWithCanonicalMapping.lowercased()
        }
        let everyName = Set(names.map(key))
        var used: Set<String> = []
        return names.map { name in
            if used.insert(key(name)).inserted { return name }
            let suffix = (name as NSString).pathExtension
            let stem = suffix.isEmpty ? name : String(name.dropLast(suffix.count + 1))
            var number = 2
            while true {
                let candidate = suffix.isEmpty ? "\(stem) (\(number))" : "\(stem) (\(number)).\(suffix)"
                let candidateKey = key(candidate)
                if !everyName.contains(candidateKey), used.insert(candidateKey).inserted {
                    return candidate
                }
                number += 1
            }
        }
    }

    /// Opens everything selected and works out what to declare.
    ///
    /// Two selected items can share a name: a Recents or search window shows
    /// `Videos.png` from two folders side by side. Both paste into one folder,
    /// so every one after the first is named the way Explorer's "keep both"
    /// names it, `Videos (2).png`. This used to refuse the whole selection, so
    /// one clash among 83 items sent none of them.
    public static func hold(_ urls: [URL]) throws -> CrateHeldSelection {
        _ = descriptorLimitRaised
        var files: [CrateHeldFile] = []
        var trees: [CrateHeldTree] = []
        var declared: [(path: String, size: UInt64, isDirectory: Bool)] = []
        var sources: [Source?] = []

        func fail() {
            for file in files { file.release() }
            for tree in trees { tree.release() }
        }

        let names = distinctNames(urls.map(\.lastPathComponent))
        var renamedCount = 0
        for (url, base) in zip(urls, names) {
            if base != url.lastPathComponent {
                renamedCount += 1
            }

            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                let tree: CrateHeldTree
                do {
                    tree = try CrateHeldTree.hold(treeAt: url)
                } catch {
                    fail()
                    throw error
                }
                let index = trees.count
                trees.append(tree)
                declared.append((base, 0, true))
                sources.append(nil)
                for entry in tree.entries {
                    declared.append(("\(base)/\(entry.path)", entry.byteCount, entry.isDirectory))
                    sources.append(entry.isDirectory
                                   ? nil
                                   : .entry(treeIndex: index, entry: entry))
                }
                continue
            }

            let held: CrateHeldFile
            do {
                held = try CrateHeldFile.hold(fileAt: url)
            } catch {
                fail()
                throw error
            }
            files.append(held)
            declared.append((base, held.byteCount, false))
            sources.append(.file(held))
        }
        if renamedCount > 0 {
            ServalLog.event(.clipboardSent,
                            "renamed \(renamedCount) copied item(s) with duplicate top-level names")
        }

        guard !declared.isEmpty else { throw CrateError.refused }
        let name = urls.count == 1
            ? (urls[0].lastPathComponent)
            : "\(urls.count) items"
        return CrateHeldSelection(files: files, trees: trees, sources: sources,
                                  declared: declared, name: name)
    }
}

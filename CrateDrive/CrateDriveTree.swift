import Foundation
import FSKit

/// One file or folder on the drive.
///
/// Immutable once built. A copy's contents never change after the PC offered
/// them, so a node can be handed to the kernel and read from any thread
/// without a lock.
final class CrateDriveNode: FSItem, @unchecked Sendable {
    let id: UInt64
    let parentID: UInt64
    let name: String
    let isDirectory: Bool
    let size: UInt64
    /// The copy folder this belongs to and the entry it reads, for a file.
    let folder: String
    let entryIndex: Int
    let time: timespec
    /// Filled while the tree is built, then only read.
    fileprivate(set) var children: [CrateDriveNode] = []
    fileprivate var byName: [String: CrateDriveNode] = [:]

    init(id: UInt64, parentID: UInt64, name: String, isDirectory: Bool, size: UInt64,
         folder: String, entryIndex: Int, time: timespec) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.folder = folder
        self.entryIndex = entryIndex
        self.time = time
    }

    func child(named name: String) -> CrateDriveNode? {
        byName[CrateDriveTree.key(name)]
    }

    fileprivate func adopt(_ child: CrateDriveNode) {
        children.append(child)
        byName[CrateDriveTree.key(child.name)] = child
    }

    func attributes() -> FSItem.Attributes {
        let attributes = FSItem.Attributes()
        attributes.type = isDirectory ? .directory : .file
        // Writable bits on purpose, although the volume is read-only: Finder
        // copies the mode, and a pasted file should arrive as ordinary as one
        // copied from any other disk rather than read-only.
        attributes.mode = UInt32(isDirectory ? (S_IFDIR | 0o755) : (S_IFREG | 0o644))
        attributes.linkCount = isDirectory ? 2 : 1
        attributes.uid = getuid()
        attributes.gid = getgid()
        attributes.flags = 0
        attributes.size = isDirectory ? 0 : size
        attributes.allocSize = isDirectory ? 0 : size
        attributes.fileID = FSItem.Identifier(rawValue: id) ?? .invalid
        attributes.parentID = FSItem.Identifier(rawValue: parentID) ?? .invalid
        attributes.modifyTime = time
        attributes.changeTime = time
        attributes.accessTime = time
        attributes.birthTime = time
        return attributes
    }
}

/// What the drive shows, mirrored from Serval.
///
/// ### Emptiness is the safe answer
///
/// The root lists one folder per copy Serval is offering, and nothing else.
/// Every time the root is listed, and every time a name is looked up there that
/// is not already known, the tree asks Serval for its list, and if Serval
/// cannot be reached the root becomes empty. A Serval that quit, crashed, or was
/// force-quit therefore leaves a drive with nothing in it, not a folder of
/// files whose reads would all fail.
///
/// Asking is cheap. The request names the generation the tree already has, and
/// Serval answers "unchanged" in a few bytes unless something was copied.
final class CrateDriveTree: @unchecked Sendable {
    let root: CrateDriveNode
    private let lock = NSLock()
    /// One refresh at a time. A burst of lookups that all miss needs one answer.
    private let refreshLock = NSLock()
    private var generation: UInt64 = 0
    private var folders: [String: CrateDriveNode] = [:]
    /// When the root last changed. The kernel keeps its own copy of a folder's
    /// listing and only reads it again once the folder's modification time
    /// moves, so this moves every time a copy arrives or goes, and when Serval
    /// can no longer be reached.
    private var changed = timespec()
    /// Never reused, so an identifier the kernel still holds from a copy that
    /// has gone can never name a file from a newer one.
    private var nextID: UInt64 = 16

    init() {
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        root = CrateDriveNode(id: FSItem.Identifier.rootDirectory.rawValue,
                              parentID: FSItem.Identifier.parentOfRoot.rawValue,
                              name: "", isDirectory: true, size: 0,
                              folder: "", entryIndex: -1, time: now)
        changed = now
    }

    /// The root's attributes, with the time it last changed rather than the
    /// time it was mounted.
    func rootAttributes() -> FSItem.Attributes {
        let attributes = root.attributes()
        let time = lock.withLock { changed }
        attributes.modifyTime = time
        attributes.changeTime = time
        return attributes
    }

    /// Called with ``lock`` held. Strictly later than the last change, even
    /// within one clock tick, so two changes in a row never share a time.
    private func markChanged() {
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        if now.tv_sec < changed.tv_sec
            || (now.tv_sec == changed.tv_sec && now.tv_nsec <= changed.tv_nsec) {
            now = changed
            now.tv_nsec += 1
            if now.tv_nsec >= 1_000_000_000 {
                now.tv_sec += 1
                now.tv_nsec = 0
            }
        }
        changed = now
    }

    /// The copy folders at the root and the verifier that goes with them, read
    /// under one lock. A listing paired with a verifier from a refresh that
    /// landed in between would be cached by the kernel under a number it does
    /// not match, and a copy added in that gap would not show until the next
    /// change.
    ///
    /// The verifier changes whenever the root does, for the kernel's directory
    /// cache. Never zero or one; one is what every copy folder answers.
    var rootListing: (children: [CrateDriveNode], verifier: UInt64) {
        lock.withLock {
            let ordered = folders.values.sorted { $0.name < $1.name }
            return (children: ordered, verifier: generation &+ 2)
        }
    }

    func folder(named name: String) -> CrateDriveNode? {
        lock.withLock { folders[Self.key(name)] }
    }

    /// Case-insensitive and normalisation-insensitive, like the volume says it
    /// is: the kernel may hand back a name in either Unicode form.
    static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Brings the root up to date with Serval.
    func refresh() {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        let known = lock.withLock { generation }
        switch CrateDriveLink.list(knownGeneration: known) {
        case .unchanged:
            return
        case .unreachable:
            lock.withLock {
                if !folders.isEmpty {
                    ExtensionLog.say("Serval is not reachable; the drive is empty until it is")
                    markChanged()
                }
                folders.removeAll()
                generation = 0
            }
        case .manifest(let newGeneration, let copies):
            apply(copies, generation: newGeneration)
        }
    }

    private func apply(_ copies: [CrateDriveWire.Copy], generation newGeneration: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        var next: [String: CrateDriveNode] = [:]
        var built = 0
        for copy in copies {
            let key = Self.key(copy.folder)
            // A copy's contents never change, so one already built is kept, and
            // a file Finder is halfway through reading stays the same node.
            if let existing = folders[key] {
                next[key] = existing
                continue
            }
            guard Self.isUsableName(copy.folder) else { continue }
            next[key] = build(copy)
            built += 1
        }
        let dropped = folders.count - (next.count - built)
        if built > 0 || dropped > 0 { markChanged() }
        folders = next
        generation = newGeneration
        ExtensionLog.say("drive now holds \(next.count) cop(ies): \(built) new, "
                         + "\(max(0, dropped)) gone, generation \(newGeneration)")
    }

    /// Builds one copy's folder. Called with ``lock`` held.
    private func build(_ copy: CrateDriveWire.Copy) -> CrateDriveNode {
        let time = timespec(tv_sec: Int(copy.time), tv_nsec: 0)
        let top = CrateDriveNode(id: takeID(), parentID: root.id, name: copy.folder,
                                 isDirectory: true, size: 0, folder: copy.folder,
                                 entryIndex: -1, time: time)
        var directories: [String: CrateDriveNode] = ["": top]
        var skipped = 0
        for (index, entry) in copy.entries.enumerated() {
            let components = entry.path.split(separator: "/", omittingEmptySubsequences: false)
                .map(String.init)
            guard let leaf = components.last, components.allSatisfy(Self.isUsableName) else {
                skipped += 1
                continue
            }
            let parentPath = components.dropLast().joined(separator: "/")
            // Parents come before children in every manifest the PC sends. One
            // that does not is skipped rather than guessed at.
            guard let parent = directories[Self.key(parentPath)],
                  parent.child(named: leaf) == nil else {
                skipped += 1
                continue
            }
            let node = CrateDriveNode(id: takeID(), parentID: parent.id, name: leaf,
                                      isDirectory: entry.directory, size: entry.size,
                                      folder: copy.folder, entryIndex: index, time: time)
            parent.adopt(node)
            if entry.directory {
                directories[Self.key(entry.path)] = node
            }
        }
        if skipped > 0 {
            ExtensionLog.say("copy \(copy.folder): \(skipped) entr(ies) skipped as unusable")
        }
        return top
    }

    private func takeID() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    /// A name the kernel will accept as one path component.
    static func isUsableName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.contains("\0") && name.utf8.count <= 255
    }
}

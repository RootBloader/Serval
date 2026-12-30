import ExtensionFoundation
import Foundation
import FSKit

/// The Crate drive: a read-only FSKit volume holding what the PC has on its
/// clipboard.
///
/// ### Why a filesystem
///
/// Finder's paste needs a real file URL, and the bytes are on another machine
/// until somebody pastes. A File Provider extension could give the URL, but
/// Finder downloads a File Provider file whole before its copy starts, so the
/// copy window sat on "Preparing to copy" for the entire transfer and then
/// finished in an instant. A filesystem is read the ordinary way: Finder copies
/// piece by piece, each piece is fetched from the PC as it is asked for, and the
/// copy window's bar, speed, and time remaining are the transfer's.
///
/// ### What it knows
///
/// Nothing of its own. The list of files comes from Serval (see
/// ``CrateDriveTree``) and every byte is asked of Serval as the kernel reads
/// it (see ``CrateDriveLink``). Serval mounts it with `nobrowse`, so it does not
/// appear in Finder's sidebar or on the desktop.
@main
struct CrateDriveExtension: UnaryFileSystemExtension {
    var fileSystem: CrateDriveFileSystem { CrateDriveFileSystem() }
}

final class CrateDriveFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    private static let container = FSContainerIdentifier(
        uuid: UUID(uuidString: "5A7C1E0B-3F2D-4B6A-9C8E-1D2F3A4B5C6D")!)

    func probeResource(resource: FSResource,
                       replyHandler reply: @escaping @Sendable (FSProbeResult?, (any Error)?) -> Void) {
        reply(.usable(name: CrateDriveWire.volumeName, containerID: Self.container), nil)
    }

    func loadResource(resource: FSResource, options: FSTaskOptions,
                      replyHandler reply: @escaping @Sendable (FSVolume?, (any Error)?) -> Void) {
        ExtensionLog.say("loading the drive")
        containerStatus = .ready
        reply(CrateDriveVolume(), nil)
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions,
                        replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        ExtensionLog.say("unloading the drive")
        reply(nil)
    }
}

/// The volume, through the result-returning handler protocols macOS 27
/// introduced. Every reply that names an item carries its attributes, so the
/// kernel does not have to ask for them in a second round trip.
final class CrateDriveVolume: FSVolume, FSVolume.Handler, FSVolume.ReadWriteHandler,
    FSVolume.OpenCloseHandler, FSVolume.XattrHandler, @unchecked Sendable {

    private let tree = CrateDriveTree()
    /// Reads block on the network, so they run here rather than on the
    /// threads FSKit calls in on.
    private let readQueue = DispatchQueue(label: "com.rootbloader.serval.CrateFS.read",
                                          qos: .userInitiated, attributes: .concurrent)

    /// Nothing happens on open or close, so the kernel need not ask.
    var isOpenCloseInhibited: Bool { true }

    init() {
        super.init(volumeID: FSVolume.Identifier(
                       uuid: UUID(uuidString: "8E2B4D6F-1A3C-4E5B-8D7F-9A0B1C2D3E4F")!),
                   volumeName: FSFileName(string: CrateDriveWire.volumeName))
    }

    // MARK: - Volume

    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
    var maximumFileSize: UInt64 { UInt64(Int64.max) }

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let capabilities = FSVolume.SupportedCapabilities()
        capabilities.supportsHiddenFiles = true
        capabilities.supports64BitObjectIDs = true
        capabilities.supportsFastStatFS = true
        capabilities.supports2TBFiles = true
        capabilities.doesNotSupportVolumeSizes = true
        // Windows names are unique ignoring case, and so is every folder here.
        capabilities.caseFormat = .insensitive
        return capabilities
    }

    var volumeStatistics: FSStatFSResult {
        let statistics = FSStatFSResult(fileSystemTypeName: CrateDriveWire.shortName)
        statistics.blockSize = 4096
        statistics.ioSize = 1 << 20
        statistics.totalBlocks = 1
        statistics.usedBlocks = 1
        statistics.totalBytes = 4096
        statistics.usedBytes = 4096
        return statistics
    }

    var requestedMountOptions: FSVolume.MountOptions { .readOnly }

    func mount(options: FSTaskOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        ExtensionLog.say("mounted \(options.taskOptions)")
        reply(nil)
        CrateDriveLink.exitWithServal()
    }

    func unmount(replyHandler reply: @escaping @Sendable () -> Void) {
        ExtensionLog.say("unmounted")
        reply()
    }

    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    func activateVolume(options: FSTaskOptions,
                        replyHandler reply: @escaping @Sendable (FSActivateResult?, (any Error)?) -> Void) {
        tree.refresh()
        reply(FSActivateResult(rootItem: tree.root), nil)
    }

    func deactivateVolume(options: FSDeactivateOptions = [],
                          replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    // MARK: - Names

    func lookupItem(named name: FSFileName, in directory: FSItem, context: FSContext,
                    replyHandler reply: @escaping @Sendable (FSLookupItemResult?, (any Error)?) -> Void) {
        guard let directory = directory as? CrateDriveNode, let wanted = name.string else {
            reply(nil, fs_errorForPOSIXError(ENOENT))
            return
        }
        let found: CrateDriveNode?
        if directory.id == tree.root.id {
            // A name the root does not know yet may be a copy made a moment
            // ago: Serval adds it and then looks it up. Asked, never assumed.
            if let known = tree.folder(named: wanted) {
                found = known
            } else {
                tree.refresh()
                found = tree.folder(named: wanted)
            }
        } else {
            found = directory.child(named: wanted)
        }
        guard let found,
              let result = FSLookupItemResult(foundItem: found, itemName: FSFileName(string: found.name),
                                              itemAttributes: found.attributes()) else {
            reply(nil, fs_errorForPOSIXError(ENOENT))
            return
        }
        reply(result, nil)
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie,
                            verifier: FSDirectoryVerifier, attributes: FSItem.GetAttributesRequest?,
                            packer: FSDirectoryEntryPacker, context: FSContext,
                            replyHandler reply: @escaping @Sendable (FSEnumerateDirectoryResult?, (any Error)?) -> Void) {
        guard let directory = directory as? CrateDriveNode, directory.isDirectory else {
            reply(nil, fs_errorForPOSIXError(ENOTDIR))
            return
        }
        let isRoot = directory.id == tree.root.id
        // Listed fresh from the start of a listing, not for every page of it.
        if isRoot && cookie == .initial { tree.refresh() }
        // The root changes whenever Serval's list does, and the kernel keeps a
        // listing for as long as the verifier stays the same, so the root's
        // follows the list. A copy's folder never changes after it is built.
        let children: [CrateDriveNode]
        let currentVerifier: UInt64
        if isRoot {
            let listing = tree.rootListing
            children = listing.children
            currentVerifier = listing.verifier
        } else {
            children = directory.children
            currentVerifier = 1
        }

        // No "." or "..": FSKit supplies both. Packing them here as well listed
        // each twice, and a walker that trusts readdir over the names then
        // descended into "./././." until it gave up at twelve thousand entries.
        var index = Int(cookie.rawValue)
        while index < children.count {
            let node = children[index]
            let packed = packer.packEntry(
                name: FSFileName(string: node.name),
                itemType: node.isDirectory ? .directory : .file,
                itemID: FSItem.Identifier(rawValue: node.id) ?? .invalid,
                nextCookie: FSDirectoryCookie(rawValue: UInt64(index + 1)),
                attributes: attributes == nil ? nil : node.attributes())
            guard packed else { break }
            index += 1
        }
        reply(FSEnumerateDirectoryResult(verifier: currentVerifier), nil)
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, context: FSContext,
                       replyHandler reply: @escaping @Sendable (FSGetAttributesResult?, (any Error)?) -> Void) {
        guard let node = item as? CrateDriveNode else {
            reply(nil, fs_errorForPOSIXError(ENOENT))
            return
        }
        // The root is asked about before it is listed, so this is where a
        // listing the kernel is holding gets found out: the list is refreshed
        // here, and a change moves the root's modification time.
        let attributes: FSItem.Attributes
        if node.id == tree.root.id {
            tree.refresh()
            attributes = tree.rootAttributes()
        } else {
            attributes = node.attributes()
        }
        guard let result = FSGetAttributesResult(attributes: attributes) else {
            reply(nil, fs_errorForPOSIXError(ENOENT))
            return
        }
        reply(result, nil)
    }

    // MARK: - Bytes

    func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
              replyHandler reply: @escaping @Sendable (FSReadFileResult?, (any Error)?) -> Void) {
        guard let node = item as? CrateDriveNode, !node.isDirectory, node.entryIndex >= 0 else {
            reply(nil, fs_errorForPOSIXError(EISDIR))
            return
        }
        guard offset >= 0, UInt64(offset) < node.size, length > 0 else {
            reply(FSReadFileResult(bytesRead: 0, itemAttributes: node.attributes()), nil)
            return
        }
        let want = Int(min(UInt64(length), node.size - UInt64(offset),
                           UInt64(CrateDriveWire.maxReadBytes)))
        // The buffer belongs to this call, and the call is not over until
        // `reply` runs, so handing it to another queue is safe.
        nonisolated(unsafe) let target = buffer
        readQueue.async {
            let result = target.withUnsafeMutableBytes { raw in
                CrateDriveLink.read(folder: node.folder, entry: node.entryIndex,
                                    offset: UInt64(offset), length: want,
                                    into: UnsafeMutableRawBufferPointer(rebasing: raw.prefix(want)))
            }
            switch result {
            case .success(let count):
                reply(FSReadFileResult(bytesRead: count, itemAttributes: node.attributes()), nil)
            case .failure(let error):
                ExtensionLog.say("read \(node.folder) entry \(node.entryIndex) at \(offset) failed: errno \(error.code.rawValue)")
                reply(nil, fs_errorForPOSIXError(error.code.rawValue))
            }
        }
    }

    func write(contents: Data, to item: FSItem, at offset: off_t,
               replyHandler reply: @escaping @Sendable (FSWriteFileResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, context: FSContext,
                  replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes, context: FSContext,
                   replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    // MARK: - Extended attributes
    //
    // Answered here, as "there are none", so the kernel does not fall back to
    // AppleDouble. Without these, every name looked up was looked up a second
    // time as `._name`, which doubled the work of listing a large folder.

    func getXattr(named name: FSFileName, of item: FSItem, context: FSContext,
                  replyHandler reply: @escaping @Sendable (FSGetXattrResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(ENOATTR))
    }

    func setXattr(named name: FSFileName, to value: Data?, on item: FSItem, policy: FSVolume.SetXattrPolicy,
                  context: FSContext,
                  replyHandler reply: @escaping @Sendable (FSSetXattrResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func listXattrs(of item: FSItem, context: FSContext,
                    replyHandler reply: @escaping @Sendable (FSListXattrsResult?, (any Error)?) -> Void) {
        reply(FSListXattrsResult(xattrNames: []), nil)
    }

    // MARK: - Everything that would change the volume

    func createItem(named name: FSFileName, type: FSItem.ItemType, in directory: FSItem,
                    attributes newAttributes: FSItem.SetAttributesRequest, context: FSContext,
                    replyHandler reply: @escaping @Sendable (FSCreateItemResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func createSymbolicLink(named name: FSFileName, in directory: FSItem,
                            attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName,
                            context: FSContext,
                            replyHandler reply: @escaping @Sendable (FSCreateSymlinkResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func createLink(to item: FSItem, named name: FSFileName, in directory: FSItem, context: FSContext,
                    replyHandler reply: @escaping @Sendable (FSCreateLinkResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
                    to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?,
                    context: FSContext,
                    replyHandler reply: @escaping @Sendable (FSRenameItemResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func removeItem(_ item: FSItem, named name: FSFileName, from directory: FSItem, context: FSContext,
                    replyHandler reply: @escaping @Sendable (FSRemoveItemResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem, context: FSContext,
                       replyHandler reply: @escaping @Sendable (FSSetAttributesResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EROFS))
    }

    func readSymbolicLink(_ item: FSItem, context: FSContext,
                          replyHandler reply: @escaping @Sendable (FSReadSymlinkResult?, (any Error)?) -> Void) {
        reply(nil, fs_errorForPOSIXError(EINVAL))
    }
}

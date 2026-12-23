import Foundation
import Testing
@testable import MoonlightCore

/// Caracal Crate's Mac half: the range engine, integrity, and what a failure
/// leaves behind.
///
/// The wire is a seam, so every rule below is checked with no host, no stream,
/// and no network. Files are real, because the thing under test is precisely
/// that bytes survive being cut into ranges and put back together.
/// Holds a file open, declares it, and sends it as though Windows had asked.
///
/// The only way a Mac file reaches Windows: there is no eager send any more.
/// Tests about the range engine, integrity, or progress use this so they run
/// against the path that actually ships.
private func sendWhole(_ url: URL, through transfer: CrateTransfer,
                       progress: CrateTransfer.ProgressHandler? = nil) async throws -> String {
    let held = try CrateHeldFile.hold(fileAt: url)
    defer { held.release() }
    let offer = try await transfer.declare(held)
    return try await transfer.send(declared: offer.id, from: held, progress: progress)
}

@Suite struct CrateTransferTests {

    // MARK: - Round trips

    @Test func aFileSurvivesBeingCutIntoRangesAndReassembled() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: TempFile.pattern(count: 300_000))
        defer { source.cleanUp() }

        // Ranges far smaller than the file, so the engine has to do real work.
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let path = try await sendWhole(source.url, through: transfer)

        #expect(await host.committed)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == source.contents)
    }

    @Test func aHostFileReadsBackExactlyThroughTheReadAhead() async throws {
        let host = FakeCrateHost()
        let bytes = TempFile.pattern(count: 250_000)
        let descriptor = await host.offerToClient(name: "photo.raw", bytes: bytes)

        // Reads that straddle chunk boundaries, the way Finder's do.
        let landed = try await readWhole(descriptor, from: host, chunkSize: 8192, readSize: 5000)

        #expect(landed == bytes)
    }

    @Test func anEmptyFileRoundTrips() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: Data())
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 2)
        let path = try await sendWhole(source.url, through: transfer)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
    }

    @Test func aFileSmallerThanOneRangeStillTransfers() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: Data("small".utf8))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 1 << 20, concurrency: 4)
        let path = try await sendWhole(source.url, through: transfer)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("small".utf8))
    }

    // MARK: - Integrity

    @Test func theHashIsOfTheWholeFileAndCatchesACorruptedRange() async throws {
        let host = FakeCrateHost(corruptRangeAt: 8192)
        let source = try TempFile(bytes: TempFile.pattern(count: 40_000))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 2)
        // The host verifies and refuses; landing something subtly wrong where
        // somebody will open it later is worse than landing nothing.
        await #expect(throws: CrateError.corrupted) {
            _ = try await sendWhole(source.url, through: transfer)
        }
    }

    @Test func aShortRangeFromTheHostFailsTheRead() async throws {
        // A short range is transport, and that classification is what makes it
        // retryable. A host that keeps truncating exhausts the attempts and the
        // read fails; Finder then reports its own copy error rather than
        // writing a file with the wrong length.
        let host = FakeCrateHost(truncateReads: true)
        let descriptor = await host.offerToClient(name: "short.bin",
                                                  bytes: TempFile.pattern(count: 40_000))

        await #expect(throws: CrateError.transportFailed) {
            _ = try await readWhole(descriptor, from: host, chunkSize: 4096, readSize: 4096)
        }
    }

    @Test func aReadPastTheEndIsEmptyAndAReadAtTheEndIsShort() async throws {
        let host = FakeCrateHost()
        let bytes = TempFile.pattern(count: 10_000)
        let descriptor = await host.offerToClient(name: "tail.bin", bytes: bytes)
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 2)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096)

        #expect(try await reader.read(offset: 9_000, length: 4096) == bytes.subdata(in: 9_000 ..< 10_000))
        #expect(try await reader.read(offset: 10_000, length: 4096).isEmpty)
        #expect(try await reader.read(offset: 50_000, length: 4096).isEmpty)
    }

    @Test func aSequentialReaderHasTheNextChunksOnTheirWayAlready() async throws {
        let host = FakeCrateHost()
        let descriptor = await host.offerToClient(name: "movie.mov",
                                                  bytes: TempFile.pattern(count: 100_000))
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096, window: 3)

        _ = try await reader.read(offset: 0, length: 1000)
        // One chunk was asked for and three more were queued behind it.
        try await waitUntil { await host.readCount == 4 }
        #expect(await host.readCount == 4)
    }

    @Test func aReadThatJumpsFetchesOnlyWhatItAskedFor() async throws {
        // Quick Look reading a header, or Finder reading a movie's tail for a
        // thumbnail: one piece, not a window's worth.
        let host = FakeCrateHost()
        let descriptor = await host.offerToClient(name: "movie.mov",
                                                  bytes: TempFile.pattern(count: 100_000))
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096, window: 3)

        // Inside one chunk, so exactly one range answers it.
        _ = try await reader.read(offset: 20 * 4096, length: 1000)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await host.readCount == 1)
    }

    @Test func aLongReadHoldsAWindowAndNotTheFile() async throws {
        let host = FakeCrateHost()
        let bytes = TempFile.pattern(count: 400_000)
        let descriptor = await host.offerToClient(name: "big.bin", bytes: bytes)
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096, window: 3)

        var offset: UInt64 = 0
        var most = 0
        while offset < descriptor.byteCount {
            let piece = try await reader.read(offset: offset, length: 3000)
            #expect(piece == bytes.subdata(in: Int(offset) ..< Int(offset) + piece.count))
            offset += UInt64(piece.count)
            most = max(most, await reader.chunksHeldForTests)
        }
        // A hundred chunks went through it; never more than the window and the
        // one or two being read were held at once.
        #expect(most <= 3 + 2)
    }

    @Test func everyFileFailureSaysTheSameThingToThePerson() {
        // One wording, whichever way it failed. The log keeps the distinction;
        // the pill does not, because no user action differs between them.
        let all: [CrateError] = [.notStreaming, .refused, .corrupted,
                                 .malformedResponse, .transportFailed]
        #expect(Set(all.map(\.overlayMessage)).count == 1)
        #expect(all.allSatisfy { $0.overlayMessage == CrateError.pasteFailedMessage })
    }

    // MARK: - Declaring without sending

    /// The point of the lazy Mac-to-Windows path: a copy costs nothing.
    @Test func declaringAFileSendsNoBytes() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: TempFile.pattern(count: 120_000))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let held = try CrateHeldFile.hold(fileAt: source.url)
        defer { held.release() }
        let offer = try await transfer.declare(held)

        #expect(!offer.id.isEmpty)
        #expect(held.byteCount == 120_000)
        // Declared, sized, and completely empty.
        #expect(await host.receivedBytes(offer.id) == 0)
    }

    /// The declared file is the file that was copied, whatever happens to the
    /// name afterwards. A lazy paste can be minutes later, and a path is not a
    /// file — see ``CrateHeldFile``.
    @Test func aFileDeletedAfterTheCopyIsStillTheFileThatGetsPasted() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: TempFile.pattern(count: 60_000))
        let held = try CrateHeldFile.hold(fileAt: source.url)
        defer { held.release() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let offer = try await transfer.declare(held)

        // Copied, then deleted, then pasted.
        source.cleanUp()
        #expect(!FileManager.default.fileExists(atPath: source.url.path))

        await host.queuePull(offer.id)
        _ = try await transfer.awaitPullRequest()
        let path = try await transfer.send(declared: offer.id, from: held)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == source.contents)
    }

    /// And when the host finally asks, the same bytes arrive as an eager send
    /// would have delivered — same ranges, same retries, same commit.
    @Test func aDeclaredFileIsSentWhenTheHostAsksForIt() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: TempFile.pattern(count: 120_000))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let held = try CrateHeldFile.hold(fileAt: source.url)
        defer { held.release() }
        let offer = try await transfer.declare(held)
        #expect(await host.receivedBytes(offer.id) == 0)

        await host.queuePull(offer.id)
        let wanted = try await transfer.awaitPullRequest()
        #expect(wanted == offer.id)

        let path = try await transfer.send(declared: offer.id, from: held)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == source.contents)
        #expect(await host.committed)
    }

    @Test func anEmptyPollMeansAskAgainRatherThanFail() async throws {
        let host = FakeCrateHost()
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 1)
        #expect(try await transfer.awaitPullRequest() == nil)
    }

    // MARK: - Folders

    /// Builds a tree on disk and hands back its root.
    private func makeTree() throws -> URL {
        let root = TempFile.scratchURL()
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent("sub"),
                                    withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("hollow"),
                                    withIntermediateDirectories: true)
        try Data("leaf".utf8).write(to: root.appendingPathComponent("sub/leaf.txt"))
        try Data("top".utf8).write(to: root.appendingPathComponent("top.bin"))
        return root
    }

    @Test func aTreeIsWalkedIntoEntriesWithAnEmptyDirectoryKept() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }

        let tree = try CrateHeldTree.hold(treeAt: root)
        defer { tree.release() }

        let paths = Set(tree.entries.map(\.path))
        #expect(paths.contains("sub/leaf.txt"))
        #expect(paths.contains("top.bin"))
        // The case an implementation that iterates *files* loses, and nobody
        // notices until somebody copies a project skeleton.
        #expect(paths.contains("hollow"))
        #expect(tree.entries.first { $0.path == "hollow" }?.isDirectory == true)
        // Directories contribute nothing to the size Explorer is shown.
        #expect(tree.byteCount == 7)
    }

    @Test func aSymlinkIsSkippedRatherThanFollowedOutOfTheTree() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try TempFile(bytes: Data("secret".utf8))
        defer { outside.cleanUp() }
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"), withDestinationURL: outside.url)

        let tree = try CrateHeldTree.hold(treeAt: root)
        defer { tree.release() }

        // Following it would put a file from outside the copied folder inside the
        // copy, under a name the person never saw.
        #expect(!tree.entries.contains { $0.path == "escape" })
    }

    /// The check that makes `openat` safe without `RESOLVE_BENEATH`.
    @Test func anEntrySwappedAfterEnumerationIsRefused() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = try CrateHeldTree.hold(treeAt: root)
        defer { tree.release() }

        let entry = try #require(tree.entries.first { $0.path == "top.bin" })
        // Same path, different file. Reading it would send another file's bytes
        // under the name Explorer was shown.
        let target = root.appendingPathComponent("top.bin")
        try FileManager.default.removeItem(at: target)
        try Data("substituted".utf8).write(to: target)

        #expect(throws: CrateError.refused) { _ = try tree.openEntry(entry) }
    }

    @Test func declaringAFolderSendsNothingAndNamesEveryEntry() async throws {
        let host = FakeCrateHost()
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = try CrateHeldSelection.hold([root])
        defer { selection.release() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let offer = try await transfer.declare(selection)

        // One more than the tree holds: the folder itself leads the declaration,
        // because paths are relative to where they will be pasted.
        #expect(offer.entries.count == selection.declaration().count)
        #expect(offer.entries.first?.path == root.lastPathComponent)
        // A directory gets no transfer, because it carries no bytes.
        let directories = offer.entries.filter(\.isDirectory)
        #expect(directories.allSatisfy { $0.transferID.isEmpty })
        // And nothing has crossed for any of the files.
        for granted in offer.entries where !granted.isDirectory {
            #expect(await host.receivedBytes(granted.transferID) == 0)
        }
    }

    @Test func aFolderEntryIsSentWhenItsOwnTransferIsAskedFor() async throws {
        let host = FakeCrateHost()
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let selection = try CrateHeldSelection.hold([root])
        defer { selection.release() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let offer = try await transfer.declare(selection)
        let leaf = "\(root.lastPathComponent)/sub/leaf.txt"
        let wanted = try #require(offer.entries.first { $0.path == leaf })

        // Every entry is an ordinary transfer, so it is asked for and sent
        // exactly as a lone file is — which is the point of the design.
        await host.queuePull(wanted.transferID)
        #expect(try await transfer.awaitPullRequest() == wanted.transferID)

        let index = try #require(offer.entries.firstIndex { $0.path == leaf })
        let held = try #require(try selection.open(declaredAt: index))
        defer { held.release() }
        let path = try await transfer.send(declared: wanted.transferID, from: held)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("leaf".utf8))
    }

    @Test func twoCopiedItemsWithOneNameBothTravel() throws {
        // A Recents window shows Videos.png from two folders side by side, and
        // selecting both used to refuse all 83 items over that one clash.
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("crate-dupes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let macOS = base.appendingPathComponent("macOS")
        let iOS = base.appendingPathComponent("iOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: iOS, withIntermediateDirectories: true)
        let first = macOS.appendingPathComponent("Videos.png")
        let second = iOS.appendingPathComponent("videos.PNG")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)
        let other = base.appendingPathComponent("Notes.txt")
        try Data("three".utf8).write(to: other)

        let selection = try CrateHeldSelection.hold([first, second, other])
        defer { selection.release() }

        // Windows compares names without case, so these two clash there. The
        // later one is named as Explorer's "keep both" would name it.
        #expect(selection.declaration().map(\.path) == ["Videos.png", "videos (2).PNG", "Notes.txt"])
        let renamed = try #require(try selection.open(declaredAt: 1))
        defer { renamed.release() }
        var bytes = [UInt8](repeating: 0, count: 3)
        #expect(pread(renamed.descriptor, &bytes, 3, 0) == 3)
        #expect(bytes == Array("two".utf8))
    }

    @Test func aRenameNeverTakesANameThatWasAlsoSelected() {
        // "Report (2).pdf" was selected in its own right, so the copy of
        // "Report.pdf" skips past it rather than landing on it.
        let names = CrateHeldSelection.distinctNames(
            ["Report.pdf", "Report (2).pdf", "report.pdf", "Folder", "folder", "README"])
        #expect(names == ["Report.pdf", "Report (2).pdf", "report (3).pdf", "Folder", "folder (2)", "README"])
    }

    // MARK: - A folder arriving from Windows

    @Test func aFolderItemDecodesItsManifestWithParentsBeforeChildren() throws {
        let json = """
        {"sequence":7,"origin":"host","id":"h7","kind":"file","byteCount":11,
         "crateId":"s-1","name":"project","text":"",
         "entries":[{"path":"sub","directory":true},
                    {"path":"sub/leaf.txt","id":"h-2","size":4},
                    {"path":"top.bin","id":"h-3","size":7}]}
        """
        let item = try JSONDecoder().decode(ClipboardItem.self, from: Data(json.utf8))
        let file = try #require(item.file)

        #expect(file.isFolder)
        #expect(file.entries.count == 3)
        #expect(file.entries[0].isDirectory)
        // A directory carries no transfer, because it carries no bytes.
        #expect(file.entries[0].transferID.isEmpty)
        #expect(file.entries[1].transferID == "h-2")
        #expect(file.entries[1].byteCount == 4)
    }

    /// A file entry with no transfer cannot be fetched, and a set is whole or
    /// nothing — so this is malformed rather than partially usable.
    @Test func aFileEntryWithoutATransferMakesTheItemMalformed() {
        let json = """
        {"sequence":7,"origin":"host","id":"h7","kind":"file","byteCount":4,
         "crateId":"s-1","name":"project","text":"",
         "entries":[{"path":"leaf.txt","size":4}]}
        """
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(ClipboardItem.self, from: Data(json.utf8))
        }
    }

    @Test func aSingleFileItemStillCarriesNoManifest() throws {
        let json = """
        {"sequence":3,"origin":"host","id":"h3","kind":"file","byteCount":9,
         "crateId":"h-1","name":"notes.txt","text":""}
        """
        let item = try JSONDecoder().decode(ClipboardItem.self, from: Data(json.utf8))
        let file = try #require(item.file)
        // The shape folders did not change, which is what keeps a lone file
        // working against a host that predates any of this.
        #expect(!file.isFolder)
        #expect(file.entries.isEmpty)
        #expect(file.id == "h-1")
    }

    @Test func aFolderItemSurvivesAnEncodeAndDecodeRoundTrip() throws {
        let descriptor = CrateFileDescriptor(
            id: "s-4", name: "project", byteCount: 11,
            entries: [CrateOfferEntry(path: "sub", transferID: "", isDirectory: true, byteCount: 0),
                      CrateOfferEntry(path: "sub/leaf.txt", transferID: "h-9",
                                      isDirectory: false, byteCount: 11)])
        let item = ClipboardItem(id: "h4", origin: .host, sequence: 4, kind: .file,
                                 byteCount: 11, text: "", file: descriptor)

        let back = try JSONDecoder().decode(
            ClipboardItem.self, from: try JSONEncoder().encode(item))
        #expect(back.file?.entries == descriptor.entries)
    }

    // MARK: - Surviving a dropped connection

    @Test func oneDroppedConnectionDoesNotCostTheWholeTransfer() async throws {
        // Seen in testing: a 981 MB upload died at range 38 of 118
        // with URLError -1005, and took the other 117 with it. A range is
        // idempotent, so the answer is to ask again rather than to start over.
        let host = FakeCrateHost(dropConnectionOnReads: [3, 11])
        let bytes = TempFile.pattern(count: 200_000)
        let descriptor = await host.offerToClient(name: "flaky.bin", bytes: bytes)

        let landed = try await readWhole(descriptor, from: host, chunkSize: 4096, readSize: 4096)

        #expect(landed == bytes)
    }

    @Test func aSendSurvivesADroppedConnectionToo() async throws {
        let host = FakeCrateHost(dropConnectionOnWrites: [2, 7])
        let source = try TempFile(bytes: TempFile.pattern(count: 150_000))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let path = try await sendWhole(source.url, through: transfer)

        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == source.contents)
    }

    @Test func aCommitSurvivesADroppedConnection() async throws {
        // A POST is not retried by URLSession, so a commit that drew a pooled
        // connection the host had just closed failed a file whose every byte
        // had arrived.
        let host = FakeCrateHost(dropConnectionOnCommits: 2)
        let source = try TempFile(bytes: TempFile.pattern(count: 20_000))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        let path = try await sendWhole(source.url, through: transfer)

        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == source.contents)
        #expect(await host.commitAttempts == 3)
    }

    @Test func aCommitThatNeverLandsStillFails() async throws {
        let host = FakeCrateHost(dropConnectionOnCommits: 100)
        let source = try TempFile(bytes: TempFile.pattern(count: 20_000))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 4)
        await #expect(throws: CrateError.transportFailed) {
            _ = try await sendWhole(source.url, through: transfer)
        }
        // Bounded, like a range.
        #expect(await host.commitAttempts == 4)
    }

    @Test func aRangeThatNeverRecoversStillFailsTheTransfer() async throws {
        // Retrying must not turn a genuinely broken host into an infinite
        // wait. Bounded attempts, then the read fails like any other.
        let host = FakeCrateHost(failReadsAfter: 0)
        let descriptor = await host.offerToClient(name: "hopeless.bin",
                                                  bytes: TempFile.pattern(count: 40_000))

        await #expect(throws: CrateError.transportFailed) {
            _ = try await readWhole(descriptor, from: host, chunkSize: 4096, readSize: 4096)
        }
    }

    @Test func anUnauthorizedRangeIsNotRetried() async throws {
        // Asking again cannot make this client own the stream. Retrying it
        // would turn one refusal into four and delay the honest answer.
        let host = FakeCrateHost(refuseReadsWith: .notStreaming)
        let descriptor = await host.offerToClient(name: "forbidden.bin",
                                                  bytes: TempFile.pattern(count: 40_000))
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 1)

        await #expect(throws: CrateError.notStreaming) {
            _ = try await transfer.fetch(id: descriptor.id, offset: 0, length: 4096)
        }
        #expect(await host.readCount == 1)
    }

    // MARK: - What a failure reports

    @Test func aFailedChunkIsAskedForAgainByTheNextRead() async throws {
        // A read that failed must not poison the chunk. Whatever reads the
        // file next, a retry or another app, deserves a real attempt rather
        // than the same stored failure.
        let host = FakeCrateHost(refuseReadsWith: .transportFailed, refusals: 4)
        let bytes = TempFile.pattern(count: 8192)
        let descriptor = await host.offerToClient(name: "second-try.bin", bytes: bytes)
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 1)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096, window: 0)

        await #expect(throws: CrateError.transportFailed) {
            _ = try await reader.read(offset: 0, length: 4096)
        }
        #expect(try await reader.read(offset: 0, length: 4096) == bytes.prefix(4096))
    }

    @Test func closingTheReaderStopsWhatIsInFlight() async throws {
        let host = FakeCrateHost(slowReads: true)
        let descriptor = await host.offerToClient(name: "slow.bin",
                                                  bytes: TempFile.pattern(count: 400_000))
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 1)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096, window: 8)

        let read = Task { try await reader.read(offset: 0, length: 4096 * 6) }
        try await Task.sleep(for: .milliseconds(30))
        await reader.close()
        let result = try? await read.value

        // Stopped rather than completed, and nothing further is fetched.
        #expect(result == nil)
        let settled = await host.readCount
        try await Task.sleep(for: .milliseconds(80))
        #expect(await host.readCount <= settled + 1)
        await #expect(throws: CancellationError.self) {
            _ = try await reader.read(offset: 0, length: 10)
        }
    }

    @Test func noMoreThanTheEngineLimitIsOnTheWireAtOnce() async throws {
        let host = FakeCrateHost(slowReads: true)
        let descriptor = await host.offerToClient(name: "wide.bin",
                                                  bytes: TempFile.pattern(count: 200_000))
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 2)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096, window: 10)

        _ = try await reader.read(offset: 0, length: 4096 * 3)
        await reader.close()
        #expect(await host.mostConcurrentReads <= 2)
    }

    // MARK: - Progress

    @Test func progressReachesTheTotalAndNeverExceedsIt() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: TempFile.pattern(count: 100_000))
        defer { source.cleanUp() }

        let recorder = ProgressRecorder()
        let transfer = CrateTransfer(transport: host, rangeSize: 4096, concurrency: 3)
        _ = try await sendWhole(source.url, through: transfer) { moved, total in
            recorder.record(moved: moved, total: total)
        }

        let samples = recorder.samples
        #expect(!samples.isEmpty)
        #expect(samples.allSatisfy { $0.moved <= $0.total })
        #expect(samples.last?.moved == 100_000)
        // Monotonic, because ranges complete out of order and a bar that went
        // backwards would be worse than no bar.
        #expect(zip(samples, samples.dropFirst()).allSatisfy { $0.moved <= $1.moved })
    }

    // MARK: - The rate ceiling

    @Test func aCeilingHoldsTheTransferToRoughlyTheRateAskedFor() async throws {
        let host = FakeCrateHost()
        // 8 Mbps is a megabyte a second, so 120 KB is 120 ms of pacing: long
        // enough that an ignored ceiling finishes far too early to be noise,
        // short enough to sit in a test suite.
        let source = try TempFile(bytes: TempFile.pattern(count: 120_000))
        defer { source.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096,
                                     concurrency: 4, rateMbps: 8)
        let started = ContinuousClock.now
        _ = try await sendWhole(source.url, through: transfer)
        let took = ContinuousClock.now - started

        // The first range is not charged for waiting, only for what follows it,
        // so the floor is one range short of the whole file: 116 KB at 1 MB/s.
        #expect(took > .milliseconds(110))
        // No upper bound worth asserting. A loaded machine can take as long as
        // it likes, and a test that fails when the build is busy is worse than
        // one that only catches the ceiling being ignored.
    }

    @Test func noCeilingAddsNoWaitAtAll() async throws {
        let host = FakeCrateHost()
        let source = try TempFile(bytes: TempFile.pattern(count: 120_000))
        defer { source.cleanUp() }

        // Zero is what the settings slider sends at its top stop.
        let transfer = CrateTransfer(transport: host, rangeSize: 4096,
                                     concurrency: 4, rateMbps: 0)
        _ = try await sendWhole(source.url, through: transfer)

        // Asserted against the gate rather than against the clock. "This
        // finished inside 500 ms" measures how busy the test machine is; "the
        // gate never moved" is the actual claim and is true at any speed.
        #expect(await transfer.pacingMarkForTests == nil)
    }

    @Test func theCeilingAppliesToAPasteAsWellAsACopy() async throws {
        let host = FakeCrateHost()
        let bytes = TempFile.pattern(count: 120_000)
        let descriptor = await host.offerToClient(name: "paced.bin", bytes: bytes)

        let transfer = CrateTransfer(transport: host, rangeSize: 4096,
                                     concurrency: 4, rateMbps: 8)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 4096)
        let started = ContinuousClock.now
        var landed = Data()
        while landed.count < bytes.count {
            landed.append(try await reader.read(offset: UInt64(landed.count), length: 16_384))
        }
        let took = ContinuousClock.now - started

        #expect(landed == bytes)
        #expect(took > .milliseconds(110))
    }

    @Test func aCeilingDoesNotBankCreditWhileTheEngineIsIdle() async throws {
        // The bug a token count invites: sit still for a minute, then send a
        // gigabyte at once because the bucket filled up. The mark is clamped
        // to now for exactly this.
        let host = FakeCrateHost()
        let first = try TempFile(bytes: TempFile.pattern(count: 40_000))
        let second = try TempFile(bytes: TempFile.pattern(count: 120_000))
        defer { first.cleanUp(); second.cleanUp() }

        let transfer = CrateTransfer(transport: host, rangeSize: 4096,
                                     concurrency: 4, rateMbps: 8)
        _ = try await sendWhole(first.url, through: transfer)
        try await Task.sleep(for: .milliseconds(300))

        let started = ContinuousClock.now
        _ = try await sendWhole(second.url, through: transfer)
        #expect(ContinuousClock.now - started > .milliseconds(110))
    }

    // MARK: - Hashing

    @Test func theHashIsStreamedRatherThanLoaded() async throws {
        // Four megabytes through a one-megabyte read window: the point is that
        // it does not need the file in memory to hash it.
        let source = try TempFile(bytes: TempFile.pattern(count: 4 << 20))
        defer { source.cleanUp() }
        let digest = try CrateTransfer.sha256(ofFileAt: source.url)
        #expect(digest.count == 64)
        #expect(digest == digest.lowercased())
        // Same bytes, same digest.
        let twin = try TempFile(bytes: source.contents)
        defer { twin.cleanUp() }
        #expect(try CrateTransfer.sha256(ofFileAt: twin.url) == digest)
    }

    // MARK: - What a finished read lets go of

    /// Finder reads each pasted file once, start to end. A file under one chunk
    /// stayed whole in memory until the server closed its reader a minute
    /// later, so a folder of photos pasted at LAN speed held about a minute of
    /// its own throughput.
    @Test func aReaderThatWalkedToTheEndLetsGoOfItsChunks() async throws {
        let host = FakeCrateHost()
        let bytes = TempFile.pattern(count: 20_000)
        let descriptor = await host.offerToClient(name: "photo.jpg", bytes: bytes)
        let transfer = CrateTransfer(transport: host, rangeSize: 8192, concurrency: 2)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 8192, window: 2)

        var landed = Data()
        while UInt64(landed.count) < descriptor.byteCount {
            landed.append(try await reader.read(offset: UInt64(landed.count), length: 5000))
        }

        #expect(landed == bytes)
        #expect(await reader.chunksHeldForTests == 0)
    }

    /// A thumbnailer reading the tail is not a finished copy, which usually
    /// comes straight back to the same file.
    @Test func aReaderThatJumpedToTheEndKeepsWhatItFetched() async throws {
        let host = FakeCrateHost()
        let bytes = TempFile.pattern(count: 20_000)
        let descriptor = await host.offerToClient(name: "movie.mov", bytes: bytes)
        let transfer = CrateTransfer(transport: host, rangeSize: 8192, concurrency: 2)
        let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                    size: descriptor.byteCount, chunkSize: 8192, window: 2)

        let tail = try await reader.read(offset: 15_000, length: 5000)

        #expect(tail == bytes.subdata(in: 15_000 ..< 20_000))
        // Chunks 1 and 2 cover bytes 8192 to 20000.
        #expect(await reader.chunksHeldForTests == 2)
    }

    // MARK: - Things on the pasteboard that are not plain files

    @Test func aNamedPipeInsideACopiedFolderIsSkippedNotWaitedOn() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(mkfifo(root.appendingPathComponent("pipe").path, 0o600) == 0)

        let tree = try CrateHeldTree.hold(treeAt: root)
        defer { tree.release() }

        // Declared, it would be asked for, and opening a pipe waits for a writer.
        #expect(!tree.entries.contains { $0.path == "pipe" })
        #expect(tree.entries.contains { $0.path == "top.bin" })
    }

    @Test func aNamedPipeCopiedByItselfFailsInsteadOfBlocking() throws {
        let pipe = TempFile.scratchURL()
        #expect(mkfifo(pipe.path, 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: pipe) }

        #expect(throws: CrateError.transportFailed) { _ = try CrateHeldFile.hold(fileAt: pipe) }
    }

    /// One descriptor is held per top-level file, and a process starts with 256.
    @Test func holdingASelectionRaisesTheOpenFileLimit() throws {
        let file = try TempFile(bytes: Data("x".utf8))
        defer { file.cleanUp() }
        let held = try CrateHeldSelection.hold([file.url])
        defer { held.release() }

        var limit = rlimit()
        #expect(getrlimit(RLIMIT_NOFILE, &limit) == 0)
        #expect(limit.rlim_cur >= min(limit.rlim_max, 10_240))
    }
}

/// Reads a whole host file through a read-ahead, sequentially, the way Finder
/// copies one out of the Crate drive.
private func readWhole(_ descriptor: CrateFileDescriptor, from host: FakeCrateHost,
                       chunkSize: Int, readSize: Int, concurrency: Int = 4) async throws -> Data {
    let transfer = CrateTransfer(transport: host, rangeSize: chunkSize, concurrency: concurrency)
    let reader = CrateReadAhead(transfer: transfer, transferID: descriptor.id,
                                size: descriptor.byteCount, chunkSize: chunkSize)
    defer { Task { await reader.close() } }
    var landed = Data()
    while UInt64(landed.count) < descriptor.byteCount {
        let piece = try await reader.read(offset: UInt64(landed.count), length: readSize)
        guard !piece.isEmpty else { break }
        landed.append(piece)
    }
    return landed
}

/// Polls rather than sleeping a guessed interval, so a slow machine only makes
/// the test slower, never wrong.
private func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
    for _ in 0 ..< 200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Doubles

/// Records progress from whichever task reports it.
private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(moved: UInt64, total: UInt64)] = []

    func record(moved: UInt64, total: UInt64) {
        lock.withLock { recorded.append((moved, total)) }
    }

    var samples: [(moved: UInt64, total: UInt64)] {
        lock.withLock { recorded }
    }
}

/// A host that stores ranges in memory and can be told to misbehave.
private actor FakeCrateHost: CrateTransporting {
    private var incoming: [String: Data] = [:]
    private var sets: [String: [CrateOfferEntry]] = [:]
    /// Bytes that actually arrived through `put`, per transfer. The buffer
    /// itself is preallocated at its declared size — as Caracal's staging file
    /// is — so its length cannot distinguish a declared file from a sent one.
    private var written: [String: Int] = [:]
    private var outgoing: [String: Data] = [:]
    private var counter = 0
    private(set) var committed = false

    private let corruptRangeAt: UInt64?
    private let truncateReads: Bool
    private let failReadsAfter: Int?
    private let slowReads: Bool
    /// Which attempt numbers drop the connection once, the way a stale pooled
    /// one does: instant failure, and fine on the next try.
    private let dropConnectionOnReads: Set<Int>
    private let dropConnectionOnWrites: Set<Int>
    /// A refusal, to prove a terminal one is not retried. Every read is refused
    /// unless ``refusals`` limits it to the first few.
    private let refuseReadsWith: CrateError?
    private let refusals: Int?
    private var readsNowInFlight = 0
    private(set) var mostConcurrentReads = 0
    private var reads = 0
    private var writes = 0
    private var droppedReads: Set<Int> = []
    private var droppedWrites: Set<Int> = []
    /// How many commits fail as a dropped connection before one lands.
    private let dropConnectionOnCommits: Int
    private(set) var commitAttempts = 0

    var readCount: Int { reads }

    init(corruptRangeAt: UInt64? = nil, truncateReads: Bool = false,
         failReadsAfter: Int? = nil, slowReads: Bool = false,
         dropConnectionOnReads: Set<Int> = [], dropConnectionOnWrites: Set<Int> = [],
         dropConnectionOnCommits: Int = 0,
         refuseReadsWith: CrateError? = nil, refusals: Int? = nil) {
        self.dropConnectionOnCommits = dropConnectionOnCommits
        self.corruptRangeAt = corruptRangeAt
        self.truncateReads = truncateReads
        self.failReadsAfter = failReadsAfter
        self.slowReads = slowReads
        self.dropConnectionOnReads = dropConnectionOnReads
        self.dropConnectionOnWrites = dropConnectionOnWrites
        self.refuseReadsWith = refuseReadsWith
        self.refusals = refusals
    }

    func offerToClient(name: String, bytes: Data) -> CrateFileDescriptor {
        counter += 1
        let id = "h-\(counter)"
        outgoing[id] = bytes
        return CrateFileDescriptor(id: id, name: name, byteCount: UInt64(bytes.count))
    }

    func offer(name: String, size: UInt64) async throws -> CrateOffer {
        counter += 1
        let id = "c-\(counter)"
        incoming[id] = Data(count: Int(size))
        return CrateOffer(id: id, name: name)
    }

    /// A folder: one transfer per file, none for a directory, in the order
    /// declared — which is the order Caracal answers in, because that
    /// order is what Explorer indexes by.
    func offerSet(name: String,
                  entries: [(path: String, size: UInt64, isDirectory: Bool)]) async throws -> CrateOffer {
        counter += 1
        let setID = "s-\(counter)"
        var granted: [CrateOfferEntry] = []
        for entry in entries {
            if entry.isDirectory {
                granted.append(CrateOfferEntry(path: entry.path, transferID: "",
                                               isDirectory: true, byteCount: 0))
                continue
            }
            counter += 1
            let id = "c-\(counter)"
            incoming[id] = Data(count: Int(entry.size))
            granted.append(CrateOfferEntry(path: entry.path, transferID: id,
                                           isDirectory: false, byteCount: entry.size))
        }
        sets[setID] = granted
        return CrateOffer(id: setID, name: name, entries: granted)
    }

    func entries(of setID: String) -> [CrateOfferEntry] { sets[setID] ?? [] }

    func put(id: String, offset: UInt64, bytes: Data) async throws {
        writes += 1
        // Once per listed attempt, then the connection is fine again — which
        // is exactly how a stale pooled connection behaves.
        if dropConnectionOnWrites.contains(writes), !droppedWrites.contains(writes) {
            droppedWrites.insert(writes)
            throw CrateError.transportFailed
        }
        guard var file = incoming[id] else { throw CrateError.refused }
        var payload = bytes
        if let corruptRangeAt, offset == corruptRangeAt, !payload.isEmpty {
            payload[payload.startIndex] = payload[payload.startIndex] &+ 1
        }
        let start = Int(offset)
        guard start + payload.count <= file.count else { throw CrateError.refused }
        file.replaceSubrange(start ..< (start + payload.count), with: payload)
        incoming[id] = file
        written[id, default: 0] += payload.count
    }

    func get(id: String, offset: UInt64, length: Int) async throws -> Data {
        readsNowInFlight += 1
        mostConcurrentReads = max(mostConcurrentReads, readsNowInFlight)
        defer { readsNowInFlight -= 1 }
        if slowReads {
            try await Task.sleep(for: .milliseconds(20))
        }
        reads += 1
        if let refuseReadsWith, reads <= (refusals ?? .max) { throw refuseReadsWith }
        if dropConnectionOnReads.contains(reads), !droppedReads.contains(reads) {
            droppedReads.insert(reads)
            throw CrateError.transportFailed
        }
        if let failReadsAfter, reads > failReadsAfter {
            throw CrateError.transportFailed
        }
        guard let file = outgoing[id] else { throw CrateError.refused }
        let start = Int(offset)
        let end = min(start + length, file.count)
        guard start <= end else { throw CrateError.refused }
        let slice = file.subdata(in: start ..< end)
        return truncateReads && slice.count > 1 ? slice.dropLast() : slice
    }

    /// Transfers the fake host will ask the client to send, in order.
    private var pullQueue: [String] = []

    func queuePull(_ id: String) { pullQueue.append(id) }

    func pull() async throws -> String? {
        guard !pullQueue.isEmpty else { return nil }
        return pullQueue.removeFirst()
    }

    /// How much of a transfer has actually crossed, so a test can prove that
    /// declaring a file costs nothing.
    func receivedBytes(_ id: String) -> Int { written[id] ?? 0 }

    func commit(id: String, sha256: String) async throws -> String {
        commitAttempts += 1
        if commitAttempts <= dropConnectionOnCommits { throw CrateError.transportFailed }
        guard let file = incoming[id] else { throw CrateError.refused }
        let landed = TempFile.scratchURL()
        try file.write(to: landed)
        // The host is the one that verifies, exactly as Caracal does.
        guard try CrateTransfer.sha256(ofFileAt: landed) == sha256 else {
            try? FileManager.default.removeItem(at: landed)
            throw CrateError.corrupted
        }
        committed = true
        return landed.path
    }
}

/// A real file on disk, because the thing under test is that bytes survive.
private struct TempFile {
    let url: URL
    let contents: Data

    init(bytes: Data) throws {
        url = TempFile.scratchURL()
        contents = bytes
        try bytes.write(to: url)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: url)
    }

    static func scratchURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("crate-test-\(UUID().uuidString)")
    }

    /// Not zeroes, and not a short cycle either.
    ///
    /// The point of the pattern is that a range taken from the wrong offset
    /// looks *different*. `index * 31 + 7` did not achieve that: it repeats
    /// every 256 bytes, every range size here is a multiple of 256, and so two
    /// ranges from different offsets were byte-identical and a misplaced range
    /// was invisible. A test that cannot fail is worse than no test.
    ///
    /// Xorshift instead: deterministic, no randomness a test could vary on,
    /// and a period far longer than any file in this suite.
    static func pattern(count: Int) -> Data {
        var bytes = Data(capacity: count)
        var state: UInt32 = 0x9E37_79B9
        for _ in 0 ..< count {
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            bytes.append(UInt8(state & 0xFF))
        }
        return bytes
    }
}

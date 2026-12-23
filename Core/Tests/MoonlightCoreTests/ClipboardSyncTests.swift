import AppKit
import Foundation
import Testing
@testable import MoonlightCore

/// The Mac half of Universal Clipboard.
///
/// The pasteboard and the wire are both seams, so every rule below is checked
/// with no window server, no host, and no stream. The coordinator is built with
/// `samplingInterval: nil`, which leaves the observation timer off and lets a
/// test say exactly when a copy happens.
@Suite @MainActor struct ClipboardSyncTests {

    // MARK: - Baselines

    @Test func startingAStreamOverwritesNeitherClipboard() async {
        let pasteboard = FakePasteboard(text: "on this Mac before the stream")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)

        coordinator.start()
        coordinator.sampleClipboard()

        // Nothing was uploaded: the Mac's existing clipboard stays this Mac's
        // business.
        #expect(transport.uploads.isEmpty)
        // And nothing was written over it.
        #expect(pasteboard.contents == "on this Mac before the stream")
        #expect(pasteboard.writes.isEmpty)
        coordinator.stop()
    }

    @Test func theFirstCopyAfterTheBaselineIsWhatTravels() async {
        let pasteboard = FakePasteboard(text: "old")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        pasteboard.copy("new")
        coordinator.sampleClipboard()
        await transport.waitForUpload()

        #expect(transport.uploads == ["new"])
        coordinator.stop()
    }

    // MARK: - Mac to Windows

    @Test func aMacCopyIsUploadedEagerlyAndAcknowledged() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        pasteboard.copy("hello")
        coordinator.sampleClipboard()
        // Still in flight, so a paste would have to wait.
        #expect(coordinator.state.local?.state == .sending)
        #expect(!coordinator.state.pasteIsReady)

        await transport.waitForUpload()
        #expect(coordinator.state.local?.state == .applied)
        #expect(coordinator.state.pasteIsReady)
        coordinator.stop()
    }

    @Test func aNonTextCopyDoesNotClearTheOtherSide() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        // A file, an image, or a private type: the change count moves and the
        // text read comes back nil.
        pasteboard.copyNonText()
        coordinator.sampleClipboard()

        #expect(transport.uploads.isEmpty)
        // And it is not re-examined on every later tick.
        coordinator.sampleClipboard()
        #expect(transport.uploads.isEmpty)
        coordinator.stop()
    }

    /// A file copied in Finder declares plain text as well as a file URL, and
    /// that text is its *name*. Checking text first therefore uploaded the
    /// filename as a string and the file itself never travelled, which is
    /// exactly what "it just copies the Mac filename" looked like.
    @Test func aCopiedFileIsTreatedAsAFileAndNotAsItsName() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        pasteboard.copyFileAlsoOfferingText(URL(fileURLWithPath: "/tmp/report.pdf"),
                                            name: "report.pdf")
        coordinator.sampleClipboard()

        // Nothing went up the text route.
        #expect(transport.uploads.isEmpty)
        coordinator.stop()
    }

    /// The engine is optional on the coordinator, and a nil one made every file
    /// payload inert in both directions while text carried on working. That is
    /// a silent failure, so it gets a test of its own.
    @Test func withoutACrateEngineAFileCopyIsIgnoredRatherThanSentAsText() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        pasteboard.copyFileAlsoOfferingText(URL(fileURLWithPath: "/tmp/notes.txt"),
                                            name: "notes.txt")
        coordinator.sampleClipboard()

        #expect(transport.uploads.isEmpty)
        // And it is not re-examined on every later tick.
        coordinator.sampleClipboard()
        #expect(transport.uploads.isEmpty)
        coordinator.stop()
    }

    // MARK: - A host file offered without being fetched

    /// The whole point of the Crate drive: a file copied on Windows
    /// reaches the pasteboard as a usable URL and **no bytes cross the
    /// network**. Copying a 2 GB file and never pasting it must cost nothing.
    @Test func aHostFileIsOfferedWithoutBeingFetched() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: URL(fileURLWithPath: "/tmp/domain/holiday.mov"))
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-1", origin: .host, sequence: 1, kind: .file,
            byteCount: 2_000_000_000, text: "",
            file: CrateFileDescriptor(id: "h-1", name: "holiday.mov",
                                      byteCount: 2_000_000_000)))
        await offering.settled()

        #expect(offering.offered.map(\.id) == ["h-1"])
        #expect(pasteboard.fileWrites == [URL(fileURLWithPath: "/tmp/domain/holiday.mov")])
        coordinator.stop()
    }

    /// The pasteboard is emptied *before* the item becomes available, and that
    /// ordering is the whole of it. Making the file available takes a moment,
    /// and anything left on the pasteboard through that window would be pasted
    /// instead — silently landing whatever was copied last.
    @Test func thePasteboardIsEmptiedBeforeAnOfferBecomesAvailable() async {
        let pasteboard = FakePasteboard(text: "something older")
        let transport = FakeTransport()
        let offering = FakeOffering(url: URL(fileURLWithPath: "/tmp/domain/new.bin"))
        offering.pasteboard = pasteboard
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-2", origin: .host, sequence: 1, kind: .file,
            byteCount: 10, text: "",
            file: CrateFileDescriptor(id: "h-2", name: "new.bin", byteCount: 10)))
        await offering.settled()

        #expect(pasteboard.clears == 1)
        // Already cleared by the time the offer was made, not afterwards.
        #expect(offering.clearsWhenAsked == 1)
        coordinator.stop()
    }

    /// The extension is off until somebody enables it in System Settings, and
    /// a clipboard that quietly stopped carrying files would be a worse answer
    /// than one that carries them the old way.
    @Test func anUnavailableExtensionFallsBackToFetchingTheFile() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: nil)
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-3", origin: .host, sequence: 1, kind: .file,
            byteCount: 4, text: "",
            file: CrateFileDescriptor(id: "h-3", name: "small.bin", byteCount: 4)))
        await offering.settled()

        // It asked, was refused, and did not simply give up.
        #expect(offering.offered.map(\.id) == ["h-3"])
        coordinator.stop()
    }

    // MARK: - When the Crate drive is off

    /// With the drive off, a copied file is never degraded into its name.
    ///
    /// A file copied in Finder also offers plain text, and that text is the
    /// filename, so "fall through to the text branch" is how copying a bundle
    /// put the string "Example.icon" on the Windows clipboard.
    @Test func withTheDriveOffACopiedFileIsNeverSentAsItsName() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: nil, isAvailable: false)
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        coordinator.start()

        pasteboard.copyFileAlsoOfferingText(URL(fileURLWithPath: "/tmp/Example.icon"),
                                            name: "Example.icon")
        coordinator.sampleClipboard()
        await offering.settled()

        #expect(transport.uploads.isEmpty)
        #expect(offering.offered.isEmpty)
        coordinator.stop()
    }

    /// Sending needs no drive. The drive is how a file from Windows reaches
    /// Finder; a copy made here goes to Windows through Crate alone. Refusing
    /// it whenever the drive read as off left Windows pasting the copy before.
    @Test func withTheDriveOffAFileCopiedHereStillTravels() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("serval-send-\(UUID().uuidString).txt")
        try Data("notes".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: nil, isAvailable: false)
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering,
                                          crate: CrateTransfer(transport: LoopbackCrateHost()))
        coordinator.start()

        pasteboard.copyFileAlsoOfferingText(file, name: file.lastPathComponent)
        coordinator.sampleClipboard()
        #expect(await eventually { !transport.fileUploads.isEmpty })

        #expect(transport.fileUploads.first?.kind == .file)
        #expect(transport.uploads.isEmpty)
        coordinator.stop()
    }

    @Test func withCrateOffTextStillTravels() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: nil, isAvailable: false)
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        coordinator.start()

        pasteboard.copy("still works")
        coordinator.sampleClipboard()
        await transport.waitForUpload()

        #expect(transport.uploads == ["still works"])
        coordinator.stop()
    }

    /// And a host file arriving while it is off is ignored rather than
    /// downloaded, which is the half that used to happen anyway.
    @Test func withCrateOffAHostFileIsIgnoredRatherThanDownloaded() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: nil, isAvailable: false)
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-9", origin: .host, sequence: 1, kind: .file,
            byteCount: 900_000_000, text: "",
            file: CrateFileDescriptor(id: "h-9", name: "big.iso", byteCount: 900_000_000)))
        await offering.settled()

        #expect(offering.offered.isEmpty)
        #expect(pasteboard.fileWrites.isEmpty)
        coordinator.stop()
    }

    /// A pasteboard write that fails must not be reported as ready.
    ///
    /// A URL the sandboxed app cannot read is accepted locally and reaches no
    /// other process, so the app reads its own write back while every other
    /// process — Finder included — sees an empty pasteboard. The pill said
    /// "Ready to paste" over a clipboard with nothing in it.
    @Test func aFileThatCannotReachThePasteboardIsNotReportedAsReady() async {
        let pasteboard = FakePasteboard(text: "")
        pasteboard.refusesFileWrites = true
        let transport = FakeTransport()
        let offering = FakeOffering(url: URL(fileURLWithPath: "/tmp/domain/unreachable.bin"))
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        let overlays = OverlayRecorder()
        coordinator.onOverlayChange = { overlays.record($0) }
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-4", origin: .host, sequence: 1, kind: .file,
            byteCount: 10, text: "",
            file: CrateFileDescriptor(id: "h-4", name: "unreachable.bin", byteCount: 10)))
        await offering.settled()

        #expect(pasteboard.fileWrites.isEmpty)
        #expect(!overlays.sawReady)
        coordinator.stop()
    }

    /// A copy from Windows lands without a word. The paths exist before
    /// anybody reaches Finder, and Finder's own copy window reports the paste,
    /// so a pill here would only ever say something that is already true.
    @Test func aHostFileLandsWithoutAnyPill() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: URL(fileURLWithPath: "/Volumes/Serval Crate/c/a.txt"))
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        let overlays = OverlayRecorder()
        coordinator.onOverlayChange = { overlays.record($0) }
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-5", origin: .host, sequence: 1, kind: .file,
            byteCount: 10, text: "",
            file: CrateFileDescriptor(id: "h-5", name: "a.txt", byteCount: 10)))
        await offering.settled()

        #expect(pasteboard.fileWrites.count == 1)
        #expect(overlays.stages.isEmpty)
        coordinator.stop()
    }

    /// A copy that could not be offered says so, once, even with no paste
    /// waiting on it. It used to rely on a "Preparing" pill timing out.
    @Test func aHostFileThatCannotBeOfferedSaysSo() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: nil)
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        let overlays = OverlayRecorder()
        coordinator.onOverlayChange = { overlays.record($0) }
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-6", origin: .host, sequence: 1, kind: .file,
            byteCount: 10, text: "",
            file: CrateFileDescriptor(id: "h-6", name: "b.txt", byteCount: 10)))
        await offering.settled()

        #expect(overlays.stages == [.failed(CrateError.pasteFailedMessage)])
        coordinator.stop()
    }

    /// A folder Windows could only partly describe is announced, because it
    /// would otherwise arrive short without anybody knowing.
    @Test func aShortFolderIsAnnouncedWithWhatIsMissing() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let offering = FakeOffering(url: URL(fileURLWithPath: "/Volumes/Serval Crate/c/Project"))
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        let overlays = OverlayRecorder()
        coordinator.onOverlayChange = { overlays.record($0) }
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "i-7", origin: .host, sequence: 1, kind: .file,
            byteCount: 10, text: "",
            file: CrateFileDescriptor(id: "s-7", name: "Project", byteCount: 10,
                                      entries: [CrateOfferEntry(path: "Project", transferID: "",
                                                                isDirectory: true, byteCount: 0)],
                                      skippedCount: 3)))
        await offering.settled()

        #expect(overlays.last?.stage == .ready)
        #expect(overlays.last?.message.contains("3 items would not fit") == true)
        coordinator.stop()
    }

    @Test func identicalTextCopiedTwiceUploadsTwice() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        pasteboard.copy("same words")
        coordinator.sampleClipboard()
        await transport.waitForUpload()
        pasteboard.copy("same words")
        coordinator.sampleClipboard()
        await transport.waitForUpload(count: 2)

        #expect(transport.uploads == ["same words", "same words"])
        coordinator.stop()
    }

    // MARK: - Windows to Mac

    @Test func aHostItemIsWrittenToThePasteboardAndItsEchoSuppressed() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        transport.publish(text: "from windows", sequence: 1)
        await transport.waitForPollsHandled()

        #expect(pasteboard.contents == "from windows")
        // Sampling right after the write must not read it back as a fresh Mac
        // copy and upload it.
        coordinator.sampleClipboard()
        #expect(transport.uploads.isEmpty)
        coordinator.stop()
    }

    @Test func anIdenticalUserCopyAfterAHostItemIsNotSuppressed() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        transport.publish(text: "shared", sequence: 1)
        await transport.waitForPollsHandled()
        coordinator.sampleClipboard()
        #expect(transport.uploads.isEmpty)

        // The user copies the same words again on the Mac. Suppression is by
        // change count, not by text, so this travels.
        pasteboard.copy("shared")
        coordinator.sampleClipboard()
        await transport.waitForUpload()
        #expect(transport.uploads == ["shared"])
        coordinator.stop()
    }

    @Test func aStaleHostItemLosesToWhatIsAlreadyApplied() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        transport.publish(text: "newer", sequence: 5)
        await transport.waitForPollsHandled()
        #expect(pasteboard.contents == "newer")

        // A poll that was in flight comes back with an older item. The broker's
        // sequence is the referee, so this one is dropped rather than pasted
        // over the newer text.
        coordinator.receive(hostItem("older", sequence: 3))
        #expect(pasteboard.contents == "newer")
        coordinator.stop()
    }

    // MARK: - Paste readiness

    @Test func aPasteWithNothingPendingGoesStraightThrough() async {
        let coordinator = makeCoordinator(FakeTransport(), FakePasteboard(text: ""))
        coordinator.start()
        #expect(coordinator.requestPaste() == .sendNow)
        coordinator.stop()
    }

    @Test func aPasteRightAfterACopyWaitsForTheAcknowledgement() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport(holdUploads: true)
        var injections = 0
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onInjectPaste = { injections += 1 }
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("just copied")
        coordinator.sampleClipboard()

        #expect(coordinator.requestPaste() == .wait)
        #expect(injections == 0)
        #expect(overlays.last??.stage == .transferring)

        transport.releaseUploads(applied: true)
        await transport.waitForUpload()
        #expect(injections == 1)
        #expect(overlays.last??.stage == .completed)
        coordinator.stop()
    }

    @Test func aPasteAfterAFailedTransferNeverPastesStaleWindowsText() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport(holdUploads: true)
        var injections = 0
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onInjectPaste = { injections += 1 }
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("never lands")
        coordinator.sampleClipboard()
        #expect(coordinator.requestPaste() == .wait)

        // The host says Windows would not take it.
        transport.releaseUploads(applied: false)
        await transport.waitForUpload()

        #expect(injections == 0)
        guard case .failed(let reason)? = overlays.last??.stage else {
            Issue.record("the overlay did not report a failure")
            coordinator.stop()
            return
        }
        #expect(!reason.isEmpty)
        // No item id, no sequence, no route name in anything the user reads.
        #expect(!reason.lowercased().contains("sequence"))
        coordinator.stop()
    }

    // MARK: - Another device's Universal Clipboard

    @Test func anotherDevicesPromiseIsLeftUnreadBySampling() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        // Copying on a nearby iPhone bumps this Mac's change count with a
        // promise. Reading its data is what pulls the phone's clipboard over
        // the air, so the sampler must notice the change and read nothing.
        pasteboard.copyFromAnotherDevice("phone words")
        coordinator.sampleClipboard()
        coordinator.sampleClipboard()

        #expect(pasteboard.promisedReads == 0)
        #expect(transport.uploads.isEmpty)
        coordinator.stop()
    }

    @Test func aPasteChordRedeemsTheOtherDevicesPromise() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport(holdUploads: true)
        var injections = 0
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onInjectPaste = { injections += 1 }
        coordinator.start()

        pasteboard.copyFromAnotherDevice("phone words")
        coordinator.sampleClipboard()
        #expect(transport.uploads.isEmpty)

        // The chord is the moment somebody actually wants it: read it now,
        // send it, and inject the paste once Windows has it.
        #expect(coordinator.requestPaste() == .wait)
        #expect(pasteboard.promisedReads == 1)

        transport.releaseUploads(applied: true)
        await transport.waitForUpload()
        #expect(transport.uploads == ["phone words"])
        #expect(injections == 1)
        coordinator.stop()
    }

    @Test func aLocalCopySupersedesAHeldPromise() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        pasteboard.copyFromAnotherDevice("phone words")
        coordinator.sampleClipboard()
        pasteboard.copy("typed here")
        coordinator.sampleClipboard()

        await transport.waitForUpload()
        #expect(transport.uploads == ["typed here"])
        #expect(pasteboard.promisedReads == 0)
        coordinator.stop()
    }

    @Test func anAlreadyAppliedItemStillShowsCompletionBriefly() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("eager")
        coordinator.sampleClipboard()
        await transport.waitForUpload()
        // Eager synchronization already finished, so this pastes immediately.
        #expect(coordinator.requestPaste() == .sendNow)
        #expect(overlays.last??.stage == .completed)
        // Past tense, and its own wording. `completed` used to read exactly like
        // `transferring` — "Pasting from This Mac" — so the pill never actually
        // said the paste had finished, which is what this test was pinning.
        #expect(overlays.last??.message == "Pasted")
        coordinator.stop()
    }

    /// The pill names an item once, not once per paste.
    ///
    /// A local item stays applied until Windows copies something, and plenty of
    /// things on Windows publish nothing at all: a copied file is ignored by
    /// the host, so it never replaces the Mac's item. Announcing on every paste
    /// therefore ended up claiming text the Mac had never sent.
    @Test func theOverlayNamesAnItemOnceNotOncePerPaste() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("from the mac")
        coordinator.sampleClipboard()
        await transport.waitForUpload()

        #expect(coordinator.requestPaste() == .sendNow)
        #expect(overlays.last??.stage == .completed)
        let afterFirst = overlays.count

        // Every later paste of the same item is silent. Nothing on Windows has
        // to happen for this to be the common case.
        #expect(coordinator.requestPaste() == .sendNow)
        #expect(coordinator.requestPaste() == .sendNow)
        #expect(overlays.count == afterFirst)
        coordinator.stop()
    }

    @Test func aFreshMacCopyIsAnnouncedAgain() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("first")
        coordinator.sampleClipboard()
        await transport.waitForUpload()
        _ = coordinator.requestPaste()
        let afterFirst = overlays.count

        pasteboard.copy("second")
        coordinator.sampleClipboard()
        await transport.waitForUpload(count: 2)
        #expect(coordinator.requestPaste() == .sendNow)
        #expect(overlays.count > afterFirst)
        #expect(overlays.last??.stage == .completed)
        coordinator.stop()
    }

    @Test func aPasteAfterAHostItemSaysNothing() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("from the mac")
        coordinator.sampleClipboard()
        await transport.waitForUpload()
        _ = coordinator.requestPaste()
        let afterMac = overlays.count

        // Windows copied something, so the Mac is no longer the source.
        coordinator.receive(hostItem("from windows", sequence: 9))
        #expect(coordinator.requestPaste() == .sendNow)
        #expect(overlays.count == afterMac)
        coordinator.stop()
    }

    @Test func aHostItemArrivingWhileAPasteWaitsSatisfiesIt() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport(holdUploads: true)
        var injections = 0
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onInjectPaste = { injections += 1 }
        coordinator.start()

        pasteboard.copy("mac text")
        coordinator.sampleClipboard()
        #expect(coordinator.requestPaste() == .wait)

        // Windows copied something newer in the meantime. That is now the item
        // a paste should use, so the wait ends and one paste is injected.
        coordinator.receive(hostItem("windows text", sequence: 9))
        #expect(injections == 1)
        #expect(pasteboard.contents == "windows text")
        coordinator.stop()
    }

    // MARK: - Session lifetime

    @Test func stoppingCancelsWaitersAndDiscardsState() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("in flight")
        coordinator.sampleClipboard()
        await transport.waitForUpload()
        #expect(coordinator.state.local != nil)

        coordinator.stop()
        #expect(!coordinator.isRunning)
        #expect(coordinator.state.local == nil)
        #expect(coordinator.state.pollCursor == 0)
        #expect(overlays.last ?? nil == nil)
        // The operating-system clipboard is deliberately left alone: a
        // synchronized update outlives the stream that carried it.
        #expect(pasteboard.contents == "in flight")

        // And a stopped coordinator neither samples nor defers.
        pasteboard.copy("after the stream")
        coordinator.sampleClipboard()
        #expect(transport.uploads == ["in flight"])
        #expect(coordinator.requestPaste() == .sendNow)
    }

    @Test func aReconnectCannotApplyWorkFromTheEarlierSession() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        let coordinator = makeCoordinator(transport, pasteboard)

        coordinator.start()
        transport.publish(text: "first session", sequence: 7)
        await transport.waitForPollsHandled()
        #expect(pasteboard.contents == "first session")
        coordinator.stop()

        // The next session's broker starts its sequence over. Nothing from the
        // old one is carried across, so an item numbered below the old
        // high-water mark is still accepted.
        coordinator.start()
        #expect(coordinator.state.appliedSequence == 0)
        coordinator.receive(hostItem("second session", sequence: 1))
        #expect(pasteboard.contents == "second session")
        coordinator.stop()
    }

    @Test func aTerminalTransportRefusalStopsRatherThanRetryingForever() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport(uploadError: .notStreamOwner)
        var overlays: [ClipboardOverlayState?] = []
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onOverlayChange = { overlays.append($0) }
        coordinator.start()

        pasteboard.copy("refused")
        coordinator.sampleClipboard()
        _ = coordinator.requestPaste()
        await transport.waitForUpload()

        #expect(transport.uploads.count == 1)
        guard case .failed? = overlays.last??.stage else {
            Issue.record("a refused upload did not surface as a failure")
            coordinator.stop()
            return
        }
        coordinator.stop()
    }

    // MARK: - Races

    /// A text expander or a script writes the pasteboard and sends the paste
    /// chord within milliseconds. The sampler runs every 250 ms, so the chord
    /// used to find no local item and paste whatever Windows already held.
    @Test func aCopyJustBeforeThePasteChordIsSentFirst() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport(holdUploads: true)
        var injections = 0
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.onInjectPaste = { injections += 1 }
        coordinator.start()

        // No `sampleClipboard()`: the tick has not come round yet.
        pasteboard.copy("typed a moment ago")
        #expect(coordinator.requestPaste() == .wait)
        #expect(injections == 0)

        transport.releaseUploads(applied: true)
        await transport.waitForUpload()
        #expect(transport.uploads == ["typed a moment ago"])
        #expect(injections == 1)
        coordinator.stop()
    }

    /// One answer the poll cannot read is not a reason to stop polling. It used
    /// to end the loop for the rest of the stream, with a message about text
    /// Windows could not represent.
    @Test func aPollAnswerThatWillNotDecodeDoesNotEndThePoll() async {
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        transport.failNextPolls(with: [.invalidPayload])
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        transport.publish(text: "after the bad answer", sequence: 1)

        #expect(await eventually { pasteboard.contents == "after the bad answer" })
        coordinator.stop()
    }

    /// A rich copy from Windows empties the pasteboard and then fetches. Text
    /// that arrives while it fetches is newer, and the fetch must not land on
    /// top of it afterwards.
    @Test func aNewerHostTextItemBeatsARichCopyStillBeingFetched() async {
        let transport = FakeTransport()
        transport.holdBlobs()
        let blob = transport.hostBlob(Data(repeating: 7, count: 64))
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "h1", origin: .host, sequence: 1, kind: .rich, byteCount: 64, text: "",
            representations: [ClipboardRepresentationRef(uti: "public.png", blobID: blob,
                                                         byteCount: 64)]))
        // Until the fetch has emptied the pasteboard and is waiting on the blob.
        #expect(await eventually { pasteboard.clears > 0 })
        coordinator.receive(hostItem("the newer words", sequence: 2))
        transport.releaseBlobs()
        await transport.waitForBlobFetch()

        #expect(pasteboard.contents == "the newer words")
        #expect(pasteboard.richWrites.isEmpty)
        coordinator.stop()
    }

    /// The same fetch must not overwrite something copied on this Mac while it
    /// was waiting on the network.
    @Test func aMacCopyDuringARichFetchIsNotOverwrittenByIt() async {
        let transport = FakeTransport()
        transport.holdBlobs()
        let blob = transport.hostBlob(Data(repeating: 9, count: 64))
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()

        coordinator.receive(ClipboardItem(
            id: "h1", origin: .host, sequence: 1, kind: .rich, byteCount: 64, text: "",
            representations: [ClipboardRepresentationRef(uti: "public.png", blobID: blob,
                                                         byteCount: 64)]))
        #expect(await eventually { pasteboard.clears > 0 })
        pasteboard.copy("typed here meanwhile")
        coordinator.sampleClipboard()
        transport.releaseBlobs()
        await transport.waitForBlobFetch()
        await transport.waitForUpload()

        #expect(pasteboard.contents == "typed here meanwhile")
        #expect(pasteboard.richWrites.isEmpty)
        #expect(transport.uploads == ["typed here meanwhile"])
        coordinator.stop()
    }

    /// A failed file copy carries no text. Retrying it as text uploaded an empty
    /// string, which replaced the Windows clipboard with nothing and then pasted
    /// that.
    @Test func aFailedFileCopyIsNeverRetriedAsEmptyText() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("serval-retry-\(UUID().uuidString).txt")
        try Data("notes".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let pasteboard = FakePasteboard(text: "")
        let transport = FakeTransport()
        // An inert Crate refuses every offer, so the copy fails.
        let offering = FakeOffering(url: nil, isAvailable: false)
        let coordinator = makeCoordinator(transport, pasteboard, offering: offering)
        var injections = 0
        coordinator.onInjectPaste = { injections += 1 }
        coordinator.start()

        pasteboard.copyFile(file)
        coordinator.sampleClipboard()
        #expect(await eventually {
            if case .failed? = coordinator.state.local?.state { true } else { false }
        }, "the file copy did not fail")

        #expect(coordinator.requestPaste() == .wait)
        try await Task.sleep(for: .milliseconds(100))

        #expect(transport.uploads.isEmpty)
        #expect(injections == 0)
        coordinator.stop()
    }
}

// MARK: - Encoding

/// Images and rich text: several representations of one copy, sent eagerly.
///
/// The rules that matter are which copies take this path at all, that the bytes
/// are never touched, that it needs nothing from Caracal Crate, and that a copy
/// the host will not take still delivers its words.
@Suite @MainActor struct ClipboardRichCopyTests {
    /// Bytes that are not text and do not survive being decoded and re-encoded,
    /// so a transcode anywhere would show up as a mismatch.
    private static func bytes(_ seed: UInt8, count: Int = 4096) -> Data {
        Data((0 ..< count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }

    /// Waits until the work being waited on has actually happened.
    private func settle(until ready: () -> Bool) async {
        _ = await eventually(ready)
    }

    /// A real PNG, so AppKit reads it as a picture.
    private static func png() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    @Test func anImageTravelsWithCrateSwitchedOff() async throws {
        let transport = FakeTransport()
        let pasteboard = FakePasteboard(text: "")
        // No Crate and no drive: images are the clipboard's own.
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        pasteboard.copyRich([ClipboardRepresentation(uti: "public.png", data: Self.bytes(1))])
        coordinator.sampleClipboard()
        await settle { !transport.fileUploads.isEmpty }

        let published = transport.fileUploads.last
        #expect(published?.kind == .rich)
        #expect(published?.representations?.count == 1)
        #expect(published?.representations?.first?.uti == "public.png")
        #expect(transport.uploads.isEmpty)
    }

    @Test func everyRepresentationCrossesUnchanged() async throws {
        let transport = FakeTransport()
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        let png = Self.bytes(7)
        let rtf = Self.bytes(9, count: 1500)
        pasteboard.copyRich([ClipboardRepresentation(uti: "public.rtf", data: rtf),
                             ClipboardRepresentation(uti: "public.png", data: png)],
                            alsoText: "a caption")
        coordinator.sampleClipboard()
        await settle { !transport.fileUploads.isEmpty }

        let sent = try #require(transport.fileUploads.last?.representations)
        #expect(sent.count == 2)
        // Order is preserved, richest first, because the receiving application
        // picks by order.
        #expect(sent.map(\.uti) == ["public.rtf", "public.png"])
        // The whole claim: byte-identical on the other side, no transcode.
        #expect(transport.blob(sent[0].blobID) == rtf)
        #expect(transport.blob(sent[1].blobID) == png)
        #expect(sent[1].byteCount == UInt64(png.count))
    }

    @Test func aReceivedCopyLandsEveryRepresentationInOneWrite() async throws {
        let png = Self.bytes(3)
        let rtf = Self.bytes(5, count: 900)
        let transport = FakeTransport()
        let pngID = transport.hostBlob(png)
        let rtfID = transport.hostBlob(rtf)
        let pasteboard = FakePasteboard(text: "old")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        let before = pasteboard.changeCount
        coordinator.receive(ClipboardItem(
            id: "h1", origin: .host, sequence: 1, kind: .rich,
            byteCount: png.count + rtf.count, text: "",
            representations: [
                ClipboardRepresentationRef(uti: "public.rtf", blobID: rtfID,
                                           byteCount: UInt64(rtf.count)),
                ClipboardRepresentationRef(uti: "public.png", blobID: pngID,
                                           byteCount: UInt64(png.count))
            ]))
        await settle { !pasteboard.richWrites.isEmpty }

        let written = try #require(pasteboard.richWrites.last)
        #expect(written.map(\.uti) == ["public.rtf", "public.png"])
        #expect(written[0].data == rtf)
        #expect(written[1].data == png)
        // One clear and one write. A second write would bump the count again and
        // be read back as a fresh local copy, sending it straight back.
        #expect(pasteboard.richWrites.count == 1)
        #expect(pasteboard.changeCount == before + 2)
    }

    @Test func receivedHTMLSaysItIsUTF8() async throws {
        let html = Data("<b>caf\u{E9}</b>".utf8)
        let transport = FakeTransport()
        let id = transport.hostBlob(html)
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        coordinator.receive(ClipboardItem(
            id: "h1", origin: .host, sequence: 1, kind: .rich, byteCount: html.count, text: "",
            representations: [ClipboardRepresentationRef(uti: "public.html", blobID: id,
                                                         byteCount: UInt64(html.count))]))
        await settle { !pasteboard.richWrites.isEmpty }

        let written = try #require(pasteboard.richWrites.last?.first)
        #expect(String(decoding: written.data, as: UTF8.self) == #"<meta charset="utf-8"><b>café</b>"#)
    }

    @Test func anImageOutOfAWebPageArrivesWithoutItsEmptyHTML() async throws {
        // Chrome's "Copy image" is a PNG and HTML naming the image's address.
        // Notes and TextEdit take the HTML and draw a "?" for an address they
        // cannot load, so the HTML is left out and they take the picture.
        let png = Self.bytes(8)
        let html = Data(#"<html><body><!--StartFragment--><img src="https://example.com/a.png"/><!--EndFragment--></body></html>"#.utf8)
        let transport = FakeTransport()
        let pngID = transport.hostBlob(png)
        let htmlID = transport.hostBlob(html)
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        coordinator.receive(ClipboardItem(
            id: "h1", origin: .host, sequence: 1, kind: .rich, byteCount: png.count + html.count, text: "",
            representations: [
                ClipboardRepresentationRef(uti: "public.png", blobID: pngID, byteCount: UInt64(png.count)),
                ClipboardRepresentationRef(uti: "public.html", blobID: htmlID, byteCount: UInt64(html.count))
            ]))
        await settle { !pasteboard.richWrites.isEmpty }

        #expect(pasteboard.richWrites.last?.map(\.uti) == ["public.png"])
    }

    @Test func aParagraphsWebPicturesArriveInsideIt() async throws {
        // A selection out of a web page: words, and a picture named by address.
        // Notes and TextEdit would draw a "?" for the address, so the picture is
        // fetched, inlined, and the copy gains RTFD with the picture in it.
        let picture = Self.png()
        let html = Data(#"<html><body><p>Look <img src="https://example.com/a.png?x=1&amp;y=2"> here</p></body></html>"#.utf8)
        let transport = FakeTransport()
        let htmlID = transport.hostBlob(html)
        let pasteboard = FakePasteboard(text: "")
        let asked = Locked<[String]>([])
        let coordinator = makeCoordinator(transport, pasteboard, fetchImage: { url in
            asked.mutate { $0.append(url.absoluteString) }
            return ClipboardHTML.InlineImage(data: picture, mime: "image/png")
        })
        coordinator.start()
        defer { coordinator.stop() }

        coordinator.receive(ClipboardItem(
            id: "h1", origin: .host, sequence: 1, kind: .rich, byteCount: html.count, text: "",
            representations: [ClipboardRepresentationRef(uti: "public.html", blobID: htmlID,
                                                         byteCount: UInt64(html.count))]))
        await settle { !pasteboard.richWrites.isEmpty }

        // The address as a browser would ask for it, not as HTML escaped it.
        #expect(asked.value == ["https://example.com/a.png?x=1&y=2"])
        let written = try #require(pasteboard.richWrites.last)
        try #require(written.map(\.uti) == ["com.apple.flat-rtfd", "public.html"])
        let inlined = String(decoding: written[1].data, as: UTF8.self)
        #expect(inlined.contains("data:image/png;base64,\(picture.base64EncodedString())"))
        #expect(!inlined.contains("https://example.com"))
        // And the RTFD really holds the picture, not a placeholder for it.
        let rich = try #require(NSAttributedString(rtfd: written[0].data, documentAttributes: nil))
        var pictures: [Data] = []
        rich.enumerateAttribute(.attachment, in: NSRange(location: 0, length: rich.length)) { value, _, _ in
            if let data = (value as? NSTextAttachment)?.fileWrapper?.regularFileContents { pictures.append(data) }
        }
        #expect(pictures == [picture])
    }

    @Test func aPictureThatWillNotDownloadLeavesTheCopyAsItWas() async throws {
        let html = Data(#"<p>Look <img src="https://example.com/gone.png"> here</p>"#.utf8)
        let transport = FakeTransport()
        let htmlID = transport.hostBlob(html)
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        coordinator.receive(ClipboardItem(
            id: "h1", origin: .host, sequence: 1, kind: .rich, byteCount: html.count, text: "",
            representations: [ClipboardRepresentationRef(uti: "public.html", blobID: htmlID,
                                                         byteCount: UInt64(html.count))]))
        await settle { !pasteboard.richWrites.isEmpty }
        #expect(pasteboard.richWrites.last?.map(\.uti) == ["public.html"])
    }

    @Test func imageSourcesAreFoundInEitherQuoteAndReplacedExactly() {
        let html = #"<img src="a.png"><IMG alt=x SRC='b.png'><img data-src="c.png">"#
        #expect(ClipboardHTML.imageSources(in: html) == ["a.png", "b.png"])
        let replaced = ClipboardHTML.inlining(html, ["b.png": .init(data: Data([1, 2, 3]), mime: "image/gif")])
        #expect(replaced == #"<img src="a.png"><IMG alt=x SRC='data:image/gif;base64,AQID'><img data-src="c.png">"#)
    }

    @Test func htmlWithWordsInItStaysBesideAnImage() {
        #expect(ClipboardHTML.hasVisibleText(Data("<p>A caption <img src=\"x.png\"></p>".utf8)))
        #expect(!ClipboardHTML.hasVisibleText(Data("<html><head><style>p{}</style></head><body>&nbsp;<img src=\"x\"></body></html>".utf8)))
    }

    @Test func plainTextAloneNeverTakesTheRichPath() async throws {
        let transport = FakeTransport()
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        pasteboard.copy("just words")
        coordinator.sampleClipboard()
        await settle { !transport.uploads.isEmpty }

        #expect(transport.uploads == ["just words"])
        #expect(transport.fileUploads.isEmpty)
    }

    @Test func aCopyWindowsWouldNotTakeSendsItsWords() async throws {
        let transport = FakeTransport()
        transport.richApplied = false
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        pasteboard.copyRich([ClipboardRepresentation(uti: "public.png", data: Self.bytes(2))],
                            alsoText: "a caption")
        coordinator.sampleClipboard()
        await settle { !transport.uploads.isEmpty }

        // The plain-text half of a rich copy is genuinely what was copied, so it
        // goes rather than nothing. A *file* behaves the opposite way, because
        // its text is only its name.
        #expect(transport.uploads == ["a caption"])
    }

    @Test func aRepresentationTheHostRefusesIsLeftOut() async throws {
        let transport = FakeTransport()
        transport.refusedTypes = ["public.tiff"]
        let pasteboard = FakePasteboard(text: "")
        let coordinator = makeCoordinator(transport, pasteboard)
        coordinator.start()
        defer { coordinator.stop() }

        pasteboard.copyRich([ClipboardRepresentation(uti: "public.tiff", data: Self.bytes(4)),
                             ClipboardRepresentation(uti: "public.png", data: Self.bytes(6))])
        coordinator.sampleClipboard()
        await settle { !transport.fileUploads.isEmpty }

        let sent = try #require(transport.fileUploads.last?.representations)
        #expect(sent.map(\.uti) == ["public.png"])
    }

    @Test func anOversizedCopyLosesItsLargestRepresentationFirst() {
        let limit = ClipboardProtocol.maxRichBytes
        let kept = StreamClipboardCoordinator.fitted([
            ClipboardRepresentation(uti: "public.rtf", data: Data(count: 1000)),
            ClipboardRepresentation(uti: "public.tiff", data: Data(count: limit)),
            ClipboardRepresentation(uti: "public.png", data: Data(count: limit / 2)),
            ClipboardRepresentation(uti: "public.utf8-plain-text", data: Data(count: 10))
        ])
        #expect(kept.map(\.uti) == ["public.rtf", "public.png", "public.utf8-plain-text"])
    }

    @Test func htmlIsSentAsUTF8WhateverItWasWrittenIn() {
        let text = "<p>caf\u{E9}</p>"
        var utf16 = Data([0xFF, 0xFE])
        utf16.append(text.data(using: .utf16LittleEndian)!)
        #expect(ClipboardHTML.utf8(utf16) == Data(text.utf8))
        #expect(ClipboardHTML.utf8(Data(text.utf8)) == Data(text.utf8))
        let declared = Data(#"<meta charset="windows-1252"><p>x</p>"#.utf8)
        #expect(ClipboardHTML.declaringUTF8(declared) == declared)
    }
}

@Suite struct ClipboardEncodingTests {
    @Test(arguments: [
        "plain ascii",
        "\u{1F642}",                      // outside the BMP
        "e\u{301}",                       // combining acute, unnormalized
        "\u{65E5}\u{672C}\u{8A9E}",       // CJK
        "\u{5E9}\u{5DC}\u{5D5}\u{5DD}",   // Hebrew, right to left
        "a\tb",
        "cr\rlf\ncrlf\r\n",
        ""
    ])
    func textSurvivesTheWireExactly(_ text: String) throws {
        let body = ClipboardUploadBody(text: text)
        #expect(body.byteCount == text.utf8.count)
        #expect(ClipboardText.isRepresentableInUTF16(text))

        let encoded = try JSONEncoder().encode(body)
        let decoded = try JSONDecoder().decode(ClipboardUploadBody.self, from: encoded)
        // Byte for byte. Nothing normalizes, and CR, LF and CRLF each stay
        // what they were.
        #expect(decoded.text == text)
        #expect(Array(decoded.text.utf8) == Array(text.utf8))
    }

    @Test func invalidUtf8IsRefusedRatherThanReplaced() {
        // Every one of these decodes to U+FFFD through `String(decoding:as:)`,
        // which is the lossy behavior a clipboard must not have.
        let malformed: [[UInt8]] = [
            [0xFF],                          // never a lead byte
            [0x80],                          // continuation with no lead
            [0xC3],                          // truncated two-byte sequence
            [0xE2, 0x82],                    // truncated three-byte sequence
            [0xC0, 0xAF],                    // overlong '/'
            [0xED, 0xA0, 0x80],              // U+D800, a surrogate half
            [0xF4, 0x90, 0x80, 0x80]         // past U+10FFFF
        ]
        for bytes in malformed {
            #expect(ClipboardText.decode(bytes) == nil)
            #expect(ClipboardText.decode(Data(bytes)) == nil)
        }
    }

    @Test func aBodyWhoseCountDisagreesWithItsTextIsRefused() throws {
        let json = Data(#"{"sequence":1,"origin":"host","id":"h1","kind":"text","byteCount":99,"text":"short"}"#.utf8)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(ClipboardItem.self, from: json)
        }
    }

    @Test func aHostItemDecodesIntoAnEvent() throws {
        let json = Data(#"{"sequence":4,"origin":"host","id":"h4","kind":"text","byteCount":5,"text":"hello"}"#.utf8)
        guard case .item(let item) = try ClipboardEventBody.decode(json) else {
            Issue.record("a host item did not decode as one")
            return
        }
        #expect(item.sequence == 4)
        #expect(item.text == "hello")
    }

    @Test func aClientOriginAnswerIsACursorAdvanceWithNoPayload() throws {
        let json = Data(#"{"sequence":6,"origin":"client"}"#.utf8)
        #expect(try ClipboardEventBody.decode(json) == .cursor(sequence: 6))
    }

    @Test func aShortCopysPillReadsAsPlainWords() {
        let ready = ClipboardOverlayState(id: 1, stage: .ready, sourceName: "GAME-PC",
                                          fileName: "Project", itemCount: 24, missingCount: 3)
        #expect(ready.message == "Project (24 items) ready to paste, but 3 items would not fit")
        let done = ClipboardOverlayState(id: 2, stage: .completed, sourceName: "GAME-PC",
                                         missingCount: 1)
        #expect(done.message == "Pasted, but 1 item would not fit")
        #expect(!ready.message.contains("\u{2014}"))
    }

    @Test func anUnknownPayloadKindMovesTheCursorRatherThanWedgingThePoll() throws {
        // A newer host publishing something this build has never heard of must
        // not stop the poll loop.
        let json = Data(#"{"sequence":8,"origin":"host","id":"h8","kind":"file","byteCount":0}"#.utf8)
        #expect(try ClipboardEventBody.decode(json) == .cursor(sequence: 8))
    }
}

/// The transport contract, which is the half a stray port would show up in.
@Suite struct ClipboardTransportContractTests {
    @Test func clipboardAddsNoPortAndNoListener() {
        // Caracal v3's port map is v2's. The clipboard routes are paths on the
        // TLS API that pairing and launch already use, and nothing here opens
        // a socket of its own.
        #expect(CaracalProtocol.apiPort == 9411)
        #expect(CaracalProtocol.rtspPort == 9412)
        #expect(CaracalProtocol.controlPort == 9413)
        #expect(CaracalProtocol.videoPort == 9414)
        #expect(CaracalProtocol.audioPort == 9415)
        // Both routes are relative paths, so they can only be reached through
        // the existing `https://<host>:9411` client.
        #expect(!ClipboardProtocol.uploadPath.contains(":"))
        #expect(!ClipboardProtocol.uploadPath.hasPrefix("/"))
        #expect(!ClipboardProtocol.eventsPath.contains(":"))
        #expect(!ClipboardProtocol.eventsPath.hasPrefix("/"))
    }

    @Test func theProtocolVersionMovedWithEveryNewRoute() {
        // A v2 host has no clipboard routes, a v3 host has no Crate routes, a
        // v4 host has no restart route, and a v5 host has no clipboard blob
        // routes. The version stops Serval asking any of them for something
        // they cannot answer.
        #expect(CaracalProtocol.version == 6)
    }

    @Test func theClientOutlastsTheHostsOwnPollWindow() {
        // A request that gave up before the host answered would look like an
        // unreachable host and start a retry against a poll that is about to
        // succeed.
        #expect(ClipboardProtocol.longPollTimeout
                > TimeInterval(ClipboardProtocol.longPollSeconds))
    }
}

// MARK: - Fixtures

private func hostItem(_ text: String, sequence: UInt64) -> ClipboardItem {
    ClipboardItem(id: "h\(sequence)", origin: .host, sequence: sequence,
                  byteCount: text.utf8.count, text: text)
}

@MainActor
private func makeCoordinator(_ transport: FakeTransport,
                             _ pasteboard: FakePasteboard,
                             offering: FakeOffering? = nil,
                             crate: CrateTransfer? = nil,
                             fetchImage: ClipboardImageFetcher.Fetch? = nil) -> StreamClipboardCoordinator {
    StreamClipboardCoordinator(transport: transport,
                               pasteboard: pasteboard,
                               sourceName: "This Mac",
                               hostName: "GAME-PC",
                               crate: crate ?? (offering == nil ? nil : CrateTransfer(transport: InertCrateHost())),
                               offering: offering,
                               samplingInterval: nil,
                               // Never the network from a test.
                               fetchImage: fetchImage ?? { _ in nil },
                               rtfdTimeout: 60)
}

/// A Crate that keeps its blobs in memory, so a clipboard test can move real
/// bytes through the real transfer engine and check what arrives.
///
/// Worth the thirty lines: the claim being tested is that an image crosses
/// **unchanged**, and only an end-to-end round trip can say that. A double that
/// records calls would pass while transcoding everything.
private actor LoopbackCrateHost: CrateTransporting {
    private var blobs: [String: Data] = [:]
    private var counter = 0

    func offer(name: String, size: UInt64) async throws -> CrateOffer {
        counter += 1
        let id = "r\(counter)"
        blobs[id] = Data(count: Int(size))
        return CrateOffer(id: id, name: name)
    }

    func offerSet(name: String,
                  entries: [(path: String, size: UInt64, isDirectory: Bool)]) async throws -> CrateOffer {
        throw CrateError.refused
    }

    func put(id: String, offset: UInt64, bytes: Data) async throws {
        guard var blob = blobs[id], Int(offset) + bytes.count <= blob.count else {
            throw CrateError.refused
        }
        blob.replaceSubrange(Int(offset) ..< Int(offset) + bytes.count, with: bytes)
        blobs[id] = blob
    }

    func get(id: String, offset: UInt64, length: Int) async throws -> Data {
        guard let blob = blobs[id], Int(offset) <= blob.count else { throw CrateError.refused }
        return blob.subdata(in: Int(offset) ..< min(blob.count, Int(offset) + length))
    }

    func commit(id: String, sha256: String) async throws -> String { "/staged/\(id)" }

    func pull() async throws -> String? { nil }

    /// Seeds a blob the way the host would for a copy made over there.
    func publish(_ data: Data) -> String {
        counter += 1
        let id = "h\(counter)"
        blobs[id] = data
        return id
    }

    /// What actually landed, for the assertion that matters.
    func stored(_ id: String) -> Data? { blobs[id] }
}

/// A Crate that is present but never asked to do anything. The file rules need
/// an engine to exist; these tests are about the rules, not the transfer.
private struct InertCrateHost: CrateTransporting {
    func offer(name: String, size: UInt64) async throws -> CrateOffer { throw CrateError.refused }
    func put(id: String, offset: UInt64, bytes: Data) async throws { throw CrateError.refused }
    func get(id: String, offset: UInt64, length: Int) async throws -> Data { throw CrateError.refused }
    func commit(id: String, sha256: String) async throws -> String { throw CrateError.refused }
    func pull() async throws -> String? { nil }
    func offerSet(name: String,
                  entries: [(path: String, size: UInt64, isDirectory: Bool)]) async throws -> CrateOffer {
        throw CrateError.refused
    }
}

/// Stands in for the Crate drive. Records what it was asked to offer,
/// and answers with a URL or with nil for a Mac whose extension is disabled.
/// Remembers which overlay stages appeared.
@MainActor
private final class OverlayRecorder {
    private(set) var stages: [ClipboardOverlayState.Stage] = []
    private(set) var last: ClipboardOverlayState?

    func record(_ overlay: ClipboardOverlayState?) {
        guard let overlay else { return }
        last = overlay
        stages.append(overlay.stage)
    }

    var sawReady: Bool { stages.contains(.ready) }
}

@MainActor
private final class FakeOffering: CrateFileOffering {
    var isAvailable: Bool
    private let url: URL?
    private(set) var offered: [CrateFileDescriptor] = []
    /// Proves the ordering the real thing depends on.
    private(set) var clearsWhenAsked = 0
    var pasteboard: FakePasteboard?

    init(url: URL?, isAvailable: Bool = true) {
        self.url = url
        self.isAvailable = isAvailable
    }

    func offer(_ descriptor: CrateFileDescriptor) async -> [URL] {
        offered.append(descriptor)
        clearsWhenAsked = pasteboard?.clears ?? 0
        return url.map { [$0] } ?? []
    }

    /// The receive path runs on its own task, so a test has to let it finish
    /// before asserting. Yielding is enough because nothing here suspends on
    /// anything real.
    func settled() async {
        for _ in 0 ..< 8 { await Task.yield() }
    }
}

@MainActor
private final class FakePasteboard: ClipboardPasteboard {
    /// What is on the pasteboard, as a test reads it back.
    private(set) var contents: String?
    private(set) var changeCount = 1
    private(set) var writes: [String] = []
    private var holdsText = true

    init(text: String) {
        contents = text
    }

    func copy(_ value: String) {
        contents = value
        holdsText = true
        changeCount += 1
    }

    /// A file or an image: the count moves, the text read answers nil.
    func copyNonText() {
        holdsText = false
        changeCount += 1
    }

    /// Another device's Universal Clipboard advertisement: the count moves and
    /// the content stands behind a promise. Any later copy supersedes it, the
    /// way a real pasteboard write replaces the promise.
    private var promiseCount: Int?
    /// Content reads made while the promise stood. The sampler must leave this
    /// at zero; redeeming the promise on a paste chord moves it to one.
    private(set) var promisedReads = 0

    func copyFromAnotherDevice(_ value: String) {
        contents = value
        holdsText = true
        file = nil
        changeCount += 1
        promiseCount = changeCount
    }

    func carriesRemotePromise() -> Bool { promiseCount == changeCount }

    func text() -> String? {
        if promiseCount == changeCount {
            promisedReads += 1
            promiseCount = nil
        }
        return holdsText ? contents : nil
    }

    /// Clears the file so a later text-only copy reads as text.
    func copyTextOnly(_ value: String) {
        file = nil
        contents = value
        holdsText = true
        changeCount += 1
    }

    @discardableResult
    func write(_ value: String) -> Int {
        contents = value
        holdsText = true
        writes.append(value)
        changeCount += 1
        return changeCount
    }

    /// A copied file. `fileURL` answers it and `text` answers nil, which is
    /// what a real pasteboard does for a file.
    private(set) var file: URL?
    private(set) var fileWrites: [URL] = []

    func copyFile(_ url: URL) {
        file = url
        holdsText = false
        changeCount += 1
    }

    /// What Finder actually puts on the pasteboard for a copied file: a file
    /// URL *and* plain text, the text being the name.
    func copyFileAlsoOfferingText(_ url: URL, name: String) {
        file = url
        contents = name
        holdsText = true
        changeCount += 1
    }

    func fileURLs() -> [URL] {
        file.map { [$0] } ?? []
    }

    /// Set to make a file write fail, the way a URL the app cannot vend does.
    var refusesFileWrites = false

    @discardableResult
    func write(filesAt urls: [URL]) -> Int? {
        guard !refusesFileWrites, let url = urls.first else { return nil }
        file = url
        holdsText = false
        fileWrites.append(contentsOf: urls)
        changeCount += 1
        return changeCount
    }

    /// A copy with several representations: a screenshot, an image out of a
    /// browser, a paragraph with a picture in it.
    private(set) var offered: [ClipboardRepresentation] = []
    private(set) var richWrites: [[ClipboardRepresentation]] = []

    func copyRich(_ representations: [ClipboardRepresentation], alsoText: String? = nil) {
        offered = representations
        contents = alsoText
        holdsText = alsoText != nil
        file = nil
        changeCount += 1
    }

    func representations() -> [ClipboardRepresentation] { offered }

    /// Set to make a rich write fail the way a pasteboard that refuses the
    /// item does.
    var refusesRichWrites = false

    @discardableResult
    func write(_ representations: [ClipboardRepresentation]) -> Int? {
        guard !refusesRichWrites, !representations.isEmpty else { return nil }
        offered = representations
        richWrites.append(representations)
        holdsText = false
        changeCount += 1
        return changeCount
    }

    /// Records that it happened, because the interesting question is *when*:
    /// a lazily offered file must empty the pasteboard before it is available,
    /// so a paste in that window cannot land the previous item.
    private(set) var clears = 0

    @discardableResult
    func clear() -> Int {
        file = nil
        contents = nil
        holdsText = false
        clears += 1
        changeCount += 1
        return changeCount
    }
}

/// A host that records uploads and can be told what to answer.
private final class FakeTransport: ClipboardTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedUploads: [String] = []
    private var recordedFileUploads: [ClipboardUploadBody] = []
    private var pendingItem: ClipboardItem?
    private var nextSequence: UInt64 = 0
    private var pollsHandled = 0
    private var held: [CheckedContinuation<Bool, Never>] = []
    private var releaseValue: Bool?
    private let holdsUploads: Bool
    private let uploadError: ClipboardTransportError?

    init(holdUploads: Bool = false, uploadError: ClipboardTransportError? = nil) {
        self.holdsUploads = holdUploads
        self.uploadError = uploadError
    }

    var uploads: [String] {
        lock.withLock { recordedUploads }
    }

    var fileUploads: [ClipboardUploadBody] {
        lock.withLock { recordedFileUploads }
    }

    private var holdsBlobs = false
    private var blobFetchesEnded = 0
    private var eventFailures: [ClipboardTransportError] = []
    /// What a rich upload is answered with: false is Windows taking none of
    /// its formats.
    var richApplied = true
    /// Types `putBlob` refuses, the way the host refuses a malformed type.
    var refusedTypes: Set<String> = []
    private var blobs: [String: Data] = [:]
    private var nextBlob = 0

    func uploadFile(_ body: ClipboardUploadBody) async throws -> ClipboardUploadReceipt {
        let sequence: UInt64 = lock.withLock {
            recordedFileUploads.append(body)
            nextSequence += 1
            return nextSequence
        }
        let applied = body.kind == .rich ? richApplied : true
        return ClipboardUploadReceipt(sequence: sequence, id: "c\(sequence)", applied: applied)
    }

    func putBlob(uti: String, bytes: Data) async throws -> String {
        guard !refusedTypes.contains(uti) else { throw ClipboardTransportError.invalidPayload }
        return hostBlob(bytes)
    }

    func getBlob(id: String, byteCount: UInt64) async throws -> Data {
        defer { lock.withLock { blobFetchesEnded += 1 } }
        // Sleeps for the reason `events(after:)` does: a cancelled request ends.
        while lock.withLock({ holdsBlobs }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        guard let bytes = blob(id), UInt64(bytes.count) == byteCount else {
            throw ClipboardTransportError.invalidPayload
        }
        return bytes
    }

    /// Keeps every blob fetch waiting until `releaseBlobs()`, so a test can put
    /// something else in the middle of one.
    func holdBlobs() {
        lock.withLock { holdsBlobs = true }
    }

    func releaseBlobs() {
        lock.withLock { holdsBlobs = false }
    }

    /// Puts bytes in the host's store, as a copy made on Windows would.
    func hostBlob(_ bytes: Data) -> String {
        lock.withLock {
            nextBlob += 1
            blobs["b-\(nextBlob)"] = bytes
            return "b-\(nextBlob)"
        }
    }

    func blob(_ id: String) -> Data? {
        lock.withLock { blobs[id] }
    }

    func publish(text: String, sequence: UInt64) {
        lock.withLock {
            pendingItem = ClipboardItem(id: "h\(sequence)", origin: .host,
                                        sequence: sequence,
                                        byteCount: text.utf8.count, text: text)
        }
    }

    /// Lets held uploads through, whether or not one has reached the hold yet.
    ///
    /// The order matters: a test copies and asks to paste without ever
    /// awaiting, so the upload task may not have started when this is called.
    /// Recording the answer covers both orders.
    func releaseUploads(applied: Bool) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            releaseValue = applied
            let taken = held
            held = []
            return taken
        }
        for continuation in waiting { continuation.resume(returning: applied) }
    }

    func upload(_ text: String) async throws -> ClipboardUploadReceipt {
        lock.withLock { recordedUploads.append(text) }
        if let uploadError { throw uploadError }
        var applied = true
        if holdsUploads {
            applied = await withCheckedContinuation { continuation in
                let answer = lock.withLock { () -> Bool? in
                    if let releaseValue { return releaseValue }
                    held.append(continuation)
                    return nil
                }
                if let answer { continuation.resume(returning: answer) }
            }
        }
        let sequence = lock.withLock { () -> UInt64 in
            nextSequence += 1
            return nextSequence
        }
        return ClipboardUploadReceipt(sequence: sequence, id: "c\(sequence)",
                                      applied: applied)
    }

    /// The next polls fail with these, one each, before any answer comes back.
    func failNextPolls(with errors: [ClipboardTransportError]) {
        lock.withLock { eventFailures = errors }
    }

    /// Stands in for the host's long poll. Sleeping rather than suspending on
    /// a continuation is deliberate: `Task.sleep` throws on cancellation, which
    /// is exactly how a real poll ends when the stream does.
    func events(after sequence: UInt64) async throws -> ClipboardEvent {
        while true {
            try Task.checkCancellation()
            let failure = lock.withLock { () -> ClipboardTransportError? in
                eventFailures.isEmpty ? nil : eventFailures.removeFirst()
            }
            if let failure { throw failure }
            let ready = lock.withLock { () -> ClipboardItem? in
                guard let item = pendingItem, item.sequence > sequence else { return nil }
                pendingItem = nil
                pollsHandled += 1
                return item
            }
            if let ready { return .item(ready) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func waitForUpload(count: Int = 1) async {
        await settle { self.uploads.count >= count }
    }

    func waitForPollsHandled(count: Int = 1) async {
        await settle { self.lock.withLock { self.pollsHandled >= count } }
    }

    /// Waits for a blob fetch to finish, whether it answered or was cancelled.
    func waitForBlobFetch() async {
        await settle { self.lock.withLock { self.blobFetchesEnded > 0 } }
    }

    /// Waits for a condition, then gives the coordinator's own tasks a few
    /// turns to finish reacting to it.
    private func settle(_ condition: @Sendable () -> Bool) async {
        _ = await eventually(condition)
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// A value several tasks can touch.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        lock.withLock { stored }
    }

    func mutate(_ change: (inout Value) -> Void) {
        lock.withLock { change(&stored) }
    }
}

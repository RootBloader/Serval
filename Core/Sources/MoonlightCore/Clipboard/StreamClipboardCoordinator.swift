import Foundation

/// The wire, behind a seam. ``NvHTTPClient`` is the one implementation; the
/// synchronization tests supply their own.
public protocol ClipboardTransporting: Sendable {
    /// Hands text to the host and returns once Windows has taken it, or once
    /// the host has given up trying.
    func upload(_ text: String) async throws -> ClipboardUploadReceipt
    /// Waits for the host to publish something past `sequence`.
    func events(after sequence: UInt64) async throws -> ClipboardEvent
    /// Tells the host that a file Crate already delivered is now the clipboard.
    func uploadFile(_ body: ClipboardUploadBody) async throws -> ClipboardUploadReceipt
    /// Stores one representation of a rich copy on the host and names it.
    func putBlob(uti: String, bytes: Data) async throws -> String
    /// One representation of a rich copy made on the host.
    func getBlob(id: String, byteCount: UInt64) async throws -> Data
}

extension NvHTTPClient: ClipboardTransporting {
    public func upload(_ text: String) async throws -> ClipboardUploadReceipt {
        try await uploadClipboardText(text)
    }

    public func events(after sequence: UInt64) async throws -> ClipboardEvent {
        try await clipboardEvents(after: sequence)
    }

    public func uploadFile(_ body: ClipboardUploadBody) async throws -> ClipboardUploadReceipt {
        try await uploadClipboardFile(body)
    }

    public func putBlob(uti: String, bytes: Data) async throws -> String {
        try await putClipboardBlob(uti: uti, bytes: bytes)
    }

    public func getBlob(id: String, byteCount: UInt64) async throws -> Data {
        try await getClipboardBlob(id: id, byteCount: byteCount)
    }
}

/// Publishes a host file to this Mac without moving its bytes.
///
/// Implemented by the app's Crate drive, which is where it has to live: it
/// needs FSKit, an extension embedded in the bundle, and a mounted volume, none
/// of which belong in a package that the synchronization tests run headless.
///
/// There is no fallback. If this is unavailable, files do not travel in this
/// direction; text, images and styled text still do, on the clipboard's own
/// routes. Fetching every copied file whole instead would look like the
/// feature working while moving files nobody asked for.
@MainActor
public protocol CrateFileOffering: AnyObject {
    /// Whether files can travel at all right now.
    ///
    /// Synchronous because the pasteboard sampler is, and cheap because the
    /// answer is cached by whoever implements this; it changes only when
    /// somebody toggles a switch in System Settings.
    var isAvailable: Bool { get }

    /// Makes `descriptor` available as real file URLs, without fetching anything.
    ///
    /// The URLs must already resolve when this returns. A sandboxed app that
    /// puts a file URL on the pasteboard before the file exists gets an entry
    /// no other app can read, so an empty clipboard is what the paste finds.
    ///
    /// - Returns: the URLs to put on the pasteboard — one for a file, one for a
    ///   folder, several for a selection — or empty if it could not be offered.
    func offer(_ descriptor: CrateFileDescriptor) async -> [URL]
}

/// What the captured paste chord should do.
public enum ClipboardPasteDecision: Sendable, Equatable {
    /// The host already holds the right item. Send the paste now.
    case sendNow
    /// Swallow the chord. Either the coordinator will inject one complete
    /// Windows paste when the item lands, or it will show a failure and inject
    /// nothing. It never falls back to whatever Windows still has.
    case wait
}

/// Universal Clipboard for one stream, on this Mac's side.
///
/// ### The five jobs, kept apart
///
/// | Concern | Lives in |
/// | --- | --- |
/// | Pasteboard observation | ``ClipboardPasteboard`` |
/// | Wire protocol | ``ClipboardTransporting`` and ``ClipboardProtocol`` |
/// | Latest item and session state | ``ClipboardSessionState`` |
/// | Shortcut readiness | ``requestPaste()`` |
/// | Overlay presentation | ``ClipboardOverlayState`` and ``onOverlayChange`` |
///
/// This type is the wiring between them and holds no rules of its own.
///
/// ### What it costs the hot paths
///
/// Nothing runs on a video, audio, input, cursor, capture, or encoder thread.
/// The only recurring work is reading one integer from the pasteboard four
/// times a second on its own task, which is deliberately not tied to the
/// display link, the input monitor, the statistics sampler, or the render loop.
/// Ordinary keyboard and mouse forwarding never reaches this object; the paste
/// chord alone calls ``requestPaste()``, which reads the pasteboard's change
/// count and a few properties on the main actor, with no hop or lock. A copy
/// made since the last tick is classified there and then, which is the work
/// the next tick would have done.
@MainActor
public final class StreamClipboardCoordinator {
    /// Reads one integer from the pasteboard. Four times a second is fast
    /// enough that a copy followed by a paste is normally already in flight,
    /// and slow enough to be invisible next to anything else the app does.
    public static let samplingInterval = Duration.milliseconds(250)

    /// Bounded retry for a transfer that failed on the way. Roughly three
    /// seconds of trying in total, then the overlay says so.
    private static let retryDelays: [Duration] = [
        .milliseconds(150), .milliseconds(300), .milliseconds(600),
        .milliseconds(1_200), .milliseconds(1_200)
    ]

    /// Called whenever the overlay should change, including with nil to take it
    /// down.
    public var onOverlayChange: ((ClipboardOverlayState?) -> Void)?

    /// Asks the input controller to inject one complete Windows paste. Fired
    /// only after a deferred chord's item has actually been applied.
    public var onInjectPaste: (() -> Void)?

    public private(set) var isRunning = false

    /// What the state machine currently believes. Read by tests; the app has no
    /// reason to look.
    public private(set) var state = ClipboardSessionState()

    private let transport: any ClipboardTransporting
    /// Moves file payloads. Nil turns files off and leaves the rest of the
    /// clipboard working: text, images and styled text need no Crate.
    private let crate: CrateTransfer?
    /// Offers a host file without fetching it. Nil turns files off in that
    /// direction.
    private weak var offering: (any CrateFileOffering)?
    private let pasteboard: any ClipboardPasteboard
    /// Fetches a picture a copied page names by address. The web, except in
    /// tests.
    private let fetchImage: ClipboardImageFetcher.Fetch
    /// How long AppKit may take to put a copy's pictures into rich text. Longer
    /// in tests, where a busy machine can need more than the app allows.
    private let rtfdTimeout: TimeInterval
    /// This Mac, named for the pill when the item travelled from here.
    private let sourceName: String
    /// The PC, named for the pill when the item travelled from there. The two
    /// are not interchangeable: an overlay that names the wrong end is worse
    /// than one that names neither.
    private let hostName: String
    /// Nil drives sampling by hand, which is what the tests do. The app passes
    /// the real cadence.
    private let samplingInterval: Duration?

    private var samplingTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var uploadTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var overlayDismissTask: Task<Void, Never>?

    /// True between a swallowed paste chord and the item resolving. One at a
    /// time: holding the chord down does not queue pastes.
    private var pasteIsPending = false
    /// The change count of a Universal Clipboard promise the sampler noticed
    /// and left unread. Nil once anything supersedes it or a chord redeems it.
    private var remotePromiseChangeCount: Int?
    private var overlayCounter = 0
    /// Files declared to Windows and not yet sent, by the host's transfer id.
    /// The host sends back only the id, so this is how the file is found again.
    ///
    /// Holds each file **open**, not by name — see ``CrateHeldFile``. At most one
    /// entry: a copy supersedes the last one, and everything is released when
    /// the session ends.
    private var declared: [String: CrateHeldFile] = [:]
    /// The copied folder, held open, and which transfer carries each of its
    /// entries. One tree at a time, for the same reason as one file: a copy
    /// supersedes the last.
    ///
    /// Kept apart from ``declared`` because a tree entry is not opened until it
    /// is asked for — ten thousand files cannot each hold a descriptor, so what
    /// is held is the *directory*. See ``CrateHeldTree``.
    /// The set's progress, kept across entries so a folder's bar does not reset
    /// every time the next file starts.
    private var declaredSelection: CrateHeldSelection?
    /// Which declared entry a transfer id refers to. The host answers a pull with
    /// an id, and position is how that maps back to something openable.
    private var selectionIndex: [String: Int] = [:]
    private var pullTask: Task<Void, Never>?

    public init(transport: any ClipboardTransporting,
                pasteboard: any ClipboardPasteboard,
                sourceName: String,
                hostName: String = "the PC",
                crate: CrateTransfer? = nil,
                offering: (any CrateFileOffering)? = nil,
                samplingInterval: Duration? = StreamClipboardCoordinator.samplingInterval,
                fetchImage: @escaping ClipboardImageFetcher.Fetch = ClipboardImageFetcher.web,
                rtfdTimeout: TimeInterval = ClipboardHTML.rtfdTimeout) {
        self.transport = transport
        self.fetchImage = fetchImage
        self.rtfdTimeout = rtfdTimeout
        self.crate = crate
        self.offering = offering
        self.pasteboard = pasteboard
        self.sourceName = sourceName
        self.hostName = hostName
        self.samplingInterval = samplingInterval
    }

    // MARK: - Session lifetime

    /// Begins sharing for a live stream.
    ///
    /// Both baselines are taken here and neither clipboard is touched: whatever
    /// this Mac and Windows were holding before the stream stays where it is.
    /// The next copy on either side is the first thing that travels.
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        state.begin(changeCount: pasteboard.changeCount)
        ServalLog.event(.clipboardSessionStart,
                        "clipboard session opened; baselines taken on both sides")
        startSampling()
        startPolling()
        // Only meaningful with a transfer engine: without one no file is ever
        // declared, so nothing can be asked for.
        if crate != nil {
            pullTask = Task { [weak self] in await self?.runPullLoop() }
        }
    }

    /// Ends sharing with the stream.
    ///
    /// Cancels the outstanding long poll and any transfer, stops observing, and
    /// throws the session's sequence and payload state away. The operating
    /// system clipboards are deliberately left as they are: a synchronized
    /// update is meant to survive the stream that carried it.
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        samplingTask?.cancel()
        pollingTask?.cancel()
        pullTask?.cancel()
        uploadTask?.cancel()
        downloadTask?.cancel()
        overlayDismissTask?.cancel()
        samplingTask = nil
        pollingTask = nil
        pullTask = nil
        releaseDeclared()
        uploadTask = nil
        downloadTask = nil
        overlayDismissTask = nil
        pasteIsPending = false
        remotePromiseChangeCount = nil
        state = ClipboardSessionState()
        setOverlay(nil)
        ServalLog.event(.clipboardSessionEnd,
                        "clipboard session closed; waiters cancelled and state discarded")
    }

    // MARK: - Shortcut readiness

    /// Answers the captured paste chord, Command-V or Control-V alike.
    ///
    /// Cheap by construction: one integer read from the pasteboard and one enum
    /// comparison on the main actor, which is where the event handler already
    /// is. Anything the pasteboard gained since the last tick is classified
    /// first, which costs what the next tick would have.
    public func requestPaste() -> ClipboardPasteDecision {
        guard isRunning else { return .sendNow }

        // Looked at now rather than at the next tick. A copy made less than
        // 250 ms before the chord (a text expander, a script, Shortcuts) has
        // not been sampled yet, so without this the chord found no local item
        // and pasted whatever Windows already held. One integer read when
        // nothing changed.
        sampleClipboard()

        // A Universal Clipboard promise another device is advertising is newer
        // than anything `local` records, and this chord is the moment somebody
        // actually wants it. Reading it here is deliberate and blocking: macOS
        // pulls the other device's clipboard with its own "pasting from" bezel,
        // exactly as it does for any application pasting such a promise. Only
        // an explicit chord pays that price; the sampler never does.
        if let promised = remotePromiseChangeCount {
            remotePromiseChangeCount = nil
            if pasteboard.changeCount == promised {
                ServalLog.event(.clipboardPasteWaited,
                                "paste deferred; redeeming another device's clipboard promise")
                if classify(promised) {
                    pasteIsPending = true
                    _ = state.announceLocal()
                    showOverlay(.transferring)
                    return .wait
                }
                // Nothing sendable came of it. Whatever Windows holds is older
                // than what the person just copied, so pasting that would be
                // worse than pasting nothing.
                ServalLog.failure(.clipboardSendFailed,
                                  "the other device's clipboard promise would not materialise")
                showOverlay(.failed("The clipboard on the other device could not be read"))
                return .wait
            }
        }

        guard let local = state.local else {
            // The newest item came from Windows, or nothing has been copied
            // since the stream started. Windows already holds the right text
            // and there is nothing to say about it.
            return .sendNow
        }

        switch local.state {
        case .applied:
            // Eager synchronization already finished, so this pastes at once.
            // Say where the text came from the first time it is used and not
            // afterwards: the item stays applied until Windows copies
            // something, and a Windows file copy publishes nothing, so an
            // announcement per paste ended up claiming text the Mac never
            // sent.
            if state.announceLocal() { showOverlay(.completed) }
            return .sendNow
        case .sending:
            pasteIsPending = true
            _ = state.announceLocal()
            showOverlay(.transferring)
            ServalLog.event(.clipboardPasteWaited,
                            "paste deferred; client item still in flight")
            return .wait
        case .failed(let reason):
            // Never fall back to whatever Windows still holds. Try the transfer
            // again on the user's behalf and keep the chord swallowed.
            pasteIsPending = true
            _ = state.announceLocal()
            showOverlay(.transferring)
            if local.text.isEmpty {
                // A file, or a picture with no words, carries no text of its
                // own. Uploading its empty `text` would replace the Windows
                // clipboard with nothing and then paste that. The pasteboard
                // is read again instead, which resends the file or picture.
                if classify(pasteboard.changeCount) { return .wait }
                resolvePendingPaste(applied: false, failure: reason)
                return .wait
            }
            if let retry = state.retryLocal() {
                beginUpload(text: retry.text, generation: retry.generation)
            }
            return .wait
        }
    }

    // MARK: - Pasteboard observation

    private func startSampling() {
        guard let samplingInterval else { return }
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: samplingInterval)
                guard !Task.isCancelled, let self, isRunning else { return }
                sampleClipboard()
            }
        }
    }

    /// One observation step: read the change count, and read the contents only
    /// if it moved.
    public func sampleClipboard() {
        guard isRunning else { return }
        let count = pasteboard.changeCount
        guard state.isNewChange(count) else { return }

        // Another device's Universal Clipboard promise, noticed and left
        // unread. Reading any of its data here would make macOS pull that
        // device's clipboard over the air — bezel, radio and all — on the
        // sampler's clock, for a copy nobody may ever paste on this Mac, and
        // would then ship what a nearby iPhone copied to the host unasked. It
        // stays a promise until ``requestPaste()`` redeems it.
        if pasteboard.carriesRemotePromise() {
            state.skipChange(count)
            remotePromiseChangeCount = count
            ServalLog.event(.clipboardRemotePromiseHeld,
                            "another device's clipboard is advertised; leaving it unread "
                            + "unless a paste asks for it")
            return
        }
        remotePromiseChangeCount = nil
        classify(count)
    }

    /// Decides what a new pasteboard change is and starts it travelling.
    ///
    /// Returns whether an upload began, which is what a redeemed paste chord
    /// waits on. False means the change was looked at and deliberately not
    /// sent.
    @discardableResult
    private func classify(_ count: Int) -> Bool {
        // Files are asked about first, and that order is the whole of it. A
        // file copied in Finder declares plain text as well as a file URL - the
        // text being its *name* - so checking text first uploaded the filename
        // as a string and the file itself never travelled.
        let copied = pasteboard.fileURLs()
        if !copied.isEmpty {
            guard canSendFiles else {
                // A copied file either travels as a file or does not travel.
                // Falling through to the text branch here would upload its
                // *name*, so copying a bundle would put the string
                // "Example.icon" on the Windows clipboard.
                ServalLog.event(.clipboardSent,
                                "file copy ignored: Caracal Crate is not enabled, so this "
                                + "clipboard carries text only")
                state.skipChange(count)
                return false
            }
            let generation = state.beginLocalCopy(text: "", changeCount: count)
            supersedeDownload()
            beginFileUpload(urls: copied, generation: generation)
            return true
        }

        // Before plain text, and only ever *instead* of it. A screenshot, an
        // image out of a browser, a paragraph with a picture in it: all of these
        // carry richer representations, and most of them carry plain text as
        // well. Asking text first would send the caption and drop the picture,
        // which is the same mistake the file branch above exists to avoid.
        //
        // A copy that is only plain text answers empty here, so an ordinary
        // Command-C still takes the cheap path below.
        let rich = pasteboard.representations()
        if !rich.isEmpty {
            let text = pasteboard.text()
            let generation = state.beginLocalCopy(text: text ?? "", changeCount: count)
            supersedeDownload()
            beginRichUpload(rich, text: text, generation: generation)
            return true
        }

        if let text = pasteboard.text() {
            let generation = state.beginLocalCopy(text: text, changeCount: count)
            supersedeDownload()
            beginUpload(text: text, generation: generation)
            return true
        }

        // A private type, a folder, or several files at once. Ignored and
        // deliberately not turned into an empty item: clearing the other
        // machine's clipboard because somebody copied one of these here would
        // lose what they still wanted.
        state.skipChange(count)
        return false
    }

    /// Abandons a host item that is still being fetched or offered.
    ///
    /// Called when something newer lands on the pasteboard first. A rich or
    /// file download empties the pasteboard, waits on the network, and then
    /// writes; left running, it wrote the older Windows copy over what had
    /// just been copied here, or over a newer Windows text item.
    private func supersedeDownload() {
        downloadTask?.cancel()
        downloadTask = nil
    }

    /// Whether a file from Windows can arrive right now.
    ///
    /// Both halves are required: Crate moves the bytes, and the Crate drive is
    /// the only way a received file can reach the pasteboard without being
    /// downloaded first. Without the drive, files from Windows stay there.
    private var canReceiveFiles: Bool {
        crate != nil && offering?.isAvailable == true
    }

    /// Whether a file copied on this Mac can go to Windows. Crate alone.
    ///
    /// The drive is how a file from Windows reaches Finder, and a copy made
    /// here never touches it. Asking ``canReceiveFiles`` instead would make a
    /// drive that is off, or only reads as off for a moment while macOS
    /// re-registers an extension, ignore copies that need nothing from it, and
    /// Windows would go on pasting the copy before them.
    private var canSendFiles: Bool {
        crate != nil
    }

    // MARK: - Client to host, files

    /// Sends a copied file into the Windows session, then tells the clipboard
    /// about it.
    ///
    /// Two steps on purpose: Crate carries the bytes on its own routes, and the
    /// clipboard item that follows names the result. A long poll never carries
    /// a file, which is what keeps one from blocking the other.
    private func beginFileUpload(urls: [URL], generation: Int) {
        uploadTask?.cancel()
        uploadTask = Task { [weak self] in
            await self?.runSelectionUpload(urls: urls, generation: generation)
        }
    }

    // MARK: - Client to host, images and rich text

    private func beginRichUpload(_ representations: [ClipboardRepresentation], text: String?,
                                 generation: Int) {
        uploadTask?.cancel()
        uploadTask = Task { [weak self] in
            await self?.runRichUpload(representations, text: text, generation: generation)
        }
    }

    /// Sends every representation, then publishes an item naming them.
    ///
    /// Eager, and deliberately the opposite of the file path. That one declares
    /// and waits, because a file can be a gigabyte and may never be pasted.
    /// These are small, and the thing somebody does with a copied image is
    /// press Command-V a second later into an application that wants the bytes
    /// *now*.
    ///
    /// The clipboard's own routes, not Crate's, so this works with Crate
    /// switched off on either machine. And silent, like text: a pill for every
    /// styled paragraph would be most of the pills anyone ever saw.
    ///
    /// When the host will not take the copy, its plain text goes instead: a
    /// representation over the limit, a type it refuses, or a Windows clipboard
    /// that took none of the formats. The words are what was copied too, and
    /// arriving without their styling beats not arriving.
    private func runRichUpload(_ representations: [ClipboardRepresentation], text: String?,
                               generation: Int) async {
        let started = ContinuousClock.now
        let label = Self.describe(representations)
        let plainText = text ?? representations
            .first { $0.uti == ClipboardProtocol.plainTextType }
            .flatMap { ClipboardText.decode($0.data) }

        var sent: [ClipboardRepresentationRef] = []
        var total = 0
        for representation in Self.fitted(representations) {
            guard !Task.isCancelled, isRunning else { return }
            let bytes = representation.uti == "public.html"
                ? ClipboardHTML.utf8(representation.data)
                : representation.data
            do {
                let id = try await transport.putBlob(uti: representation.uti, bytes: bytes)
                sent.append(ClipboardRepresentationRef(uti: representation.uti, blobID: id,
                                                       byteCount: UInt64(bytes.count)))
                total += bytes.count
            } catch is CancellationError {
                return
            } catch ClipboardTransportError.invalidPayload {
                // The host would not store this one. The rest may still do.
                ServalLog.event(.clipboardSent,
                                "client to host \(label): the host refused \(representation.uti)")
            } catch {
                guard !Task.isCancelled, isRunning else { return }
                await fallBackToText(plainText, label: label, generation: generation,
                                     because: "sending \(representation.uti) failed: "
                                              + Self.logReason(for: error), error: error)
                return
            }
        }

        guard !Task.isCancelled, isRunning else { return }
        guard sent.contains(where: { $0.uti != ClipboardProtocol.plainTextType }) else {
            await fallBackToText(plainText, label: label, generation: generation,
                                 because: "nothing richer than text was stored", error: nil)
            return
        }
        do {
            let receipt = try await transport.uploadFile(ClipboardUploadBody(rich: sent))
            // Generations restart at one with each session, so an upload that
            // outlived its session must stop here rather than match the next
            // session's first copy.
            guard !Task.isCancelled, isRunning else { return }
            let elapsed = Self.milliseconds(since: started)
            guard receipt.applied else {
                await fallBackToText(plainText, label: label, generation: generation,
                                     because: "Windows took none of its formats", error: nil)
                return
            }
            // The same guard the text and file paths use. Somebody copying
            // something else while this was sending means the newest thing on
            // this Mac is no longer what just landed on the host, and applying
            // it would put the older copy back.
            guard state.localWasApplied(generation: generation,
                                        sequence: receipt.sequence) else {
                state.advanceCursor(to: receipt.sequence)
                return
            }
            ServalLog.event(.clipboardSent,
                            "client to host \(label): \(sent.count) representation(s) "
                            + "bytes=\(total) seq=\(receipt.sequence) applied in \(elapsed) ms")
            resolvePendingPaste(applied: true)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, isRunning else { return }
            await fallBackToText(plainText, label: label, generation: generation,
                                 because: "publishing the copy failed: " + Self.logReason(for: error),
                                 error: error)
        }
    }

    /// Sends a rich copy's plain text when the copy itself could not go.
    ///
    /// A refusal that means the stream is over or belongs to someone else
    /// ends here instead: the text would be refused for the same reason.
    private func fallBackToText(_ text: String?, label: String, generation: Int,
                                because reason: String, error: (any Error)?) async {
        if let error, let terminal = Self.terminalReason(for: error) {
            finishUpload(generation: generation, failure: terminal,
                         detail: "client to host \(label) refused: \(terminal)")
            return
        }
        guard let text else {
            finishUpload(generation: generation,
                         failure: "Windows would not take the copied \(label)",
                         detail: "client to host \(label): \(reason)")
            return
        }
        ServalLog.event(.clipboardSent,
                        "client to host \(label): \(reason); sending its plain text instead")
        await runUpload(text: text, generation: generation)
    }

    /// The representations that fit in one copy, in their order. The largest
    /// goes first when they do not, which is nearly always an image, so the
    /// text beside it still travels.
    static func fitted(_ representations: [ClipboardRepresentation]) -> [ClipboardRepresentation] {
        var kept = representations
        var total = kept.reduce(0) { $0 + $1.data.count }
        while total > ClipboardProtocol.maxRichBytes,
              let largest = kept.indices.max(by: { kept[$0].data.count < kept[$1].data.count }) {
            total -= kept[largest].data.count
            kept.remove(at: largest)
        }
        return kept
    }

    /// Makes the pictures in a copy's HTML travel inside it.
    ///
    /// HTML from Windows names its pictures and carries none of them: web
    /// addresses from a browser, and temporary files for Word and Outlook,
    /// which Caracal inlines before the copy leaves the PC. Mac rich text
    /// readers follow neither and draw a "?". The web ones are fetched here and
    /// inlined too, and when any picture is inline the copy also gets flat
    /// RTFD, which TextEdit and Notes read first — what Safari provides for a
    /// selection with pictures in it.
    ///
    /// HTML with no text in it is left alone: that is an image copied on its
    /// own, and it goes on as the image.
    private func withPicturesInside(_ carried: [ClipboardRepresentation]) async -> [ClipboardRepresentation] {
        guard let index = carried.firstIndex(where: { $0.uti == "public.html" }),
              ClipboardHTML.hasVisibleText(carried[index].data) else { return carried }
        var html = String(decoding: carried[index].data, as: UTF8.self)
        let sources = ClipboardHTML.imageSources(in: html)
        guard !sources.isEmpty else { return carried }

        let fetched = await ClipboardImageFetcher.fetch(sources, with: fetchImage)
        if !fetched.isEmpty {
            html = ClipboardHTML.inlining(html, fetched)
        }
        let inline = ClipboardHTML.imageSources(in: html).filter { $0.hasPrefix("data:") }.count
        guard inline > 0 else { return carried }

        var result = carried
        result[index] = ClipboardRepresentation(uti: "public.html", data: Data(html.utf8))
        if let rtfd = ClipboardHTML.rtfd(fromHTML: result[index].data, timeout: rtfdTimeout) {
            result.insert(ClipboardRepresentation(uti: "com.apple.flat-rtfd", data: rtfd), at: 0)
        }
        ServalLog.event(.clipboardReceived,
                        "host to client: \(inline) of \(sources.count) picture(s) inline, "
                        + "\(fetched.count) fetched from the web")
        return result
    }

    /// The representations that are a picture rather than text.
    private static let imageTypes: Set<String> = ["public.png", "public.jpeg", "public.tiff", "public.heic"]

    /// What the pill calls a rich copy. The richest representation names it,
    /// because that is the one somebody actually copied.
    private static func describe(_ representations: [ClipboardRepresentation]) -> String {
        guard let first = representations.first else { return "clipboard" }
        return describe(uti: first.uti)
    }

    private static func describe(uti: String) -> String {
        switch uti {
        case "public.png", "public.tiff", "public.jpeg", "public.heic": "image"
        case "public.rtf", "public.html": "formatted text"
        default: "clipboard"
        }
    }

    /// Closes every file being held for a paste that is not going to come.
    private func releaseDeclared() {
        // `declared` only ever holds the lone file of `declaredSelection`: the
        // same descriptor, not a copy. Releasing both closed that number twice,
        // and a second `close` on a number another thread had just been handed
        // by `open` or `socket` closed that thread's file instead.
        declared.removeAll()
        declaredSelection?.release()
        declaredSelection = nil
        selectionIndex.removeAll()
        loggedSelectionPull = false
    }

    private var loggedSelectionPull = false

    /// Declares what was copied and sends nothing.
    ///
    /// One path for a file, a folder, and several of either, because a copy is a
    /// *selection* and modelling it as anything narrower is what made "two files
    /// selected" do nothing at all. A lone plain file still goes on the wire
    /// without a manifest — that shape predates folders and is left alone.
    ///
    /// The host is told what exists and publishes a promise; bytes wait for
    /// ``runPullLoop()`` to hear that something over there read one, so a copy
    /// that is never pasted on Windows never crosses the network.
    private func runSelectionUpload(urls: [URL], generation: Int) async {
        guard let crate else { return }
        let started = ContinuousClock.now

        // Opened now, read later. See ``CrateHeldFile``: by the time Windows asks
        // for these bytes the paths may name something else, or nothing.
        //
        // Off the main actor. Opening can wait on an iCloud file that is not
        // downloaded or a network volume, and walking a folder is one
        // `lstat` per entry, up to `CrateProtocol.maxEntriesToHost` of them.
        // This task runs on the main actor, which is also where the stream's
        // keyboard and mouse handling runs.
        let selection: CrateHeldSelection
        do {
            selection = try await Task.detached(priority: .userInitiated) {
                try CrateHeldSelection.hold(urls)
            }.value
        } catch {
            guard !Task.isCancelled, isRunning else { return }
            finishUpload(generation: generation, failure: CrateError.pasteFailedMessage,
                         detail: "could not open what was copied: " + Self.logReason(for: error))
            return
        }
        let total = selection.byteCount
        var keep = false
        defer { if !keep { selection.release() } }
        // A newer copy, or the end of the stream, arrived while this was
        // opening. Released by the `defer` above.
        guard !Task.isCancelled, isRunning else { return }

        do {
            let offer: CrateOffer
            if let single = selection.singleFile {
                offer = try await crate.declare(single)
            } else {
                offer = try await crate.declare(selection)
            }
            guard !Task.isCancelled, isRunning else { return }

            releaseDeclared()
            declaredSelection = selection
            keep = true

            if selection.isSingleFile, let single = selection.singleFile {
                declared[offer.id] = single
            } else {
                guard !offer.entries.isEmpty else {
                    finishUpload(generation: generation, failure: CrateError.pasteFailedMessage,
                                 detail: "host accepted \(offer.id) without any entries")
                    return
                }
                // Paired by position, not by path: the host sanitises paths at
                // every level — Windows forbids characters macOS allows — so its
                // path for an entry may differ from ours. The order is guaranteed
                // and is what Explorer indexes by, so position is the only
                // reliable join.
                for (index, granted) in offer.entries.enumerated() where !granted.isDirectory {
                    selectionIndex[granted.transferID] = index
                }
            }

            let name = offer.name.isEmpty ? selection.name : offer.name
            let body = ClipboardUploadBody(declared: offer.id, name: name, byteCount: total)
            let receipt = try await transport.uploadFile(body)
            guard !Task.isCancelled, isRunning else { return }
            let elapsed = Self.milliseconds(since: started)
            guard receipt.applied else {
                releaseDeclared()
                finishUpload(generation: generation, failure: CrateError.pasteFailedMessage,
                             detail: "host declined \(offer.id) bytes=\(total) seq=\(receipt.sequence) in \(elapsed) ms")
                return
            }
            guard state.localWasApplied(generation: generation,
                                        sequence: receipt.sequence) else {
                state.advanceCursor(to: receipt.sequence)
                return
            }

            let declaredCount = selection.declaration().count
            let missing = selection.isSingleFile
                ? 0 : max(0, declaredCount - offer.entries.count)
            ServalLog.event(.clipboardSent,
                            "client to host \(offer.id) declared=\(declaredCount) "
                            + "granted=\(offer.entries.count) bytes=\(total) "
                            + "seq=\(receipt.sequence) without transfer in \(elapsed) ms")
            if missing > 0 {
                ServalLog.failure(.clipboardSendFailed,
                                  "client to host \(offer.id): Windows would not take \(missing) of "
                                  + "\(declaredCount) entr(ies); their paths are too long or "
                                  + "too deeply nested")
            }
            resolvePendingPaste(applied: true, fileName: selection.name)
            // A single file gets the pill too. It used to be suppressed here,
            // which meant the one case with nothing else on screen - no Finder
            // dialog, no Explorer progress, just a copy that looked like it had
            // done nothing - was the case with no confirmation at all. The count
            // is nil rather than 1 because `named` only appends "(N items)"
            // above 1, so a file reads "notes.txt ready to paste" either way and
            // passing a count would just be a number nobody renders.
            showOverlay(.ready, fileName: selection.name,
                        itemCount: selection.isSingleFile ? nil : offer.entries.count,
                        missingCount: missing > 0 ? missing : nil)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, isRunning else { return }
            // The error's own words, not the generic one. A copy refused for
            // its size is the one failure here somebody can act on, and saying
            // "the file could not be pasted" hid the only actionable thing.
            finishUpload(generation: generation,
                         failure: (error as? CrateError)?.overlayMessage
                             ?? CrateError.pasteFailedMessage,
                         detail: "client to host file bytes=\(total) could not be declared: "
                         + Self.logReason(for: error))
        }
    }

    // MARK: - Sending a declared file, when Windows asks

    /// Holds a long poll open for the host to say which declared file it needs.
    ///
    /// The host is an HTTP server and cannot ask for anything, so a read on
    /// that side becomes an answer to this poll. Runs for the life of the
    /// session, alongside the clipboard's own poll, and is the only thing that
    /// ever moves the bytes of a Mac-to-Windows copy.
    private func runPullLoop() async {
        guard let crate else { return }
        var failures = 0
        while !Task.isCancelled, isRunning {
            do {
                let wanted = try await crate.awaitPullRequest()
                guard !Task.isCancelled, isRunning else { return }
                failures = 0
                guard let wanted else { continue }
                if let held = declared[wanted] {
                    await sendDeclared(wanted, held: held, crate: crate, logCompletion: true)
                } else if let index = selectionIndex[wanted],
                          let selection = declaredSelection {
                    // Opened now, not at copy time: a folder holds one descriptor
                    // on its directory and entries are opened relative to it as
                    // they are asked for. See ``CrateHeldTree``.
                    if !loggedSelectionPull {
                        loggedSelectionPull = true
                        ServalLog.event(.clipboardSent,
                                        "client to host paste reading declared selection "
                                        + "(\(selectionIndex.count) file(s), bytes=\(selection.byteCount))")
                    }
                    do {
                        guard let held = try selection.open(declaredAt: index) else { continue }
                        defer { held.release() }
                        await sendDeclared(wanted, held: held, crate: crate, logCompletion: false)
                    } catch {
                        // One entry, not the selection. Explorer already asks
                        // whether to skip or stop, and failing everything here
                        // would take that choice away.
                        ServalLog.failure(.clipboardSendFailed,
                                          "entry \(index) could not be sent: "
                                          + Self.logReason(for: error))
                    }
                } else {
                    // A later copy released it. Nothing can be sent, and the
                    // host waits on this until its own timeout, so say why the
                    // paste over there failed.
                    ServalLog.failure(.clipboardSendFailed,
                                      "host asked for \(wanted), which a later copy replaced")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, isRunning else { return }
                if let reason = Self.terminalReason(for: error) {
                    ServalLog.failure(.clipboardSendFailed,
                                      "pull poll refused: \(reason)")
                    return
                }
                // A 404 is the route missing on an older Caracal. Asking again
                // every 1.2 s for the whole stream could not change that, and
                // each ask wrote a failure line.
                if (error as? CrateError) == .unsupportedByHost {
                    ServalLog.failure(.clipboardSendFailed,
                                      "pull poll stopped: " + Self.logReason(for: error))
                    return
                }
                let delay = Self.retryDelays[min(failures, Self.retryDelays.count - 1)]
                failures += 1
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// Sends a declared file, and draws nothing while it does.
    ///
    /// **No overlay in this direction, deliberately.** Explorer is already
    /// showing its own copy dialog — a real percentage, a working cancel button,
    /// and its own error reporting — because a promised file is served as
    /// `CFSTR_FILECONTENTS` with `FD_PROGRESSUI` set, which is most of the
    /// reason for publishing it that way. A pill on this Mac saying the same
    /// thing in a second place is noise, and two indicators for one transfer can
    /// only ever disagree.
    ///
    /// The other direction has no pill for the same reason. Finder reads a
    /// pasted file out of the Crate drive as the bytes arrive, so its own copy
    /// window shows the real progress.
    ///
    /// The session log still records both, because the log is not a UI: a
    /// transfer that failed still has to be explainable afterwards.
    private func sendDeclared(_ id: String, held: CrateHeldFile, crate: CrateTransfer,
                              logCompletion: Bool) async {
        let started = ContinuousClock.now

        // Its own descriptor for the duration. The copy's is closed the moment
        // somebody copies something else, and a transfer reading through a
        // descriptor that has been closed — and whose number is immediately
        // reusable — would send another file's bytes under this file's name.
        let mine: CrateHeldFile
        do {
            mine = try held.duplicate()
        } catch {
            ServalLog.failure(.clipboardSendFailed,
                              "client to host \(id) could not be reopened to send")
            return
        }
        defer { mine.release() }

        do {
            _ = try await crate.send(declared: id, from: mine)
            guard !Task.isCancelled, isRunning else { return }
            if logCompletion {
                ServalLog.event(.clipboardSent,
                                "client to host \(id) bytes=\(mine.byteCount) sent on request in "
                                + "\(Self.milliseconds(since: started)) ms")
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, isRunning else { return }
            // Not shown. Explorer's dialog is what reports this to the person,
            // and it reports it as the copy failing, which is what happened.
            ServalLog.failure(.clipboardSendFailed,
                              "client to host \(id) failed on request: "
                              + Self.logReason(for: error))
        }
    }

    // MARK: - Client to host

    private func beginUpload(text: String, generation: Int) {
        uploadTask?.cancel()
        uploadTask = Task { [weak self] in
            await self?.runUpload(text: text, generation: generation)
        }
    }

    private func runUpload(text: String, generation: Int) async {
        let byteCount = ClipboardText.byteCount(of: text)
        var attempt = 0
        let started = ContinuousClock.now

        while !Task.isCancelled {
            do {
                let receipt = try await transport.upload(text)
                guard !Task.isCancelled, isRunning else { return }
                let elapsed = Self.milliseconds(since: started)
                guard receipt.applied else {
                    finishUpload(generation: generation,
                                 failure: "\(sourceName) copied text Windows would not take",
                                 detail: "host declined bytes=\(byteCount) seq=\(receipt.sequence) in \(elapsed) ms")
                    return
                }
                guard state.localWasApplied(generation: generation,
                                            sequence: receipt.sequence) else {
                    // A newer copy replaced this one while it was in flight.
                    // The cursor still moves so the poll never replays it.
                    state.advanceCursor(to: receipt.sequence)
                    return
                }
                ServalLog.event(.clipboardSent,
                                "client to host text bytes=\(byteCount) seq=\(receipt.sequence) applied in \(elapsed) ms")
                resolvePendingPaste(applied: true)
                return
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, isRunning else { return }
                if let reason = Self.terminalReason(for: error) {
                    finishUpload(generation: generation, failure: reason,
                                 detail: "client to host text bytes=\(byteCount) refused: \(reason)")
                    return
                }
                guard attempt < Self.retryDelays.count else {
                    finishUpload(generation: generation,
                                 failure: "Could not reach the PC to share the clipboard",
                                 detail: "client to host text bytes=\(byteCount) gave up after \(attempt + 1) attempts")
                    return
                }
                let delay = Self.retryDelays[attempt]
                attempt += 1
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
        }
    }

    /// A copy from this Mac that did not reach Windows.
    ///
    /// Said at once, not only when a paste is waiting on it. Windows still holds
    /// whatever was copied before, so a copy that failed quietly pasted the
    /// previous thing, or nothing Explorer could use, with no word as to why.
    private func finishUpload(generation: Int, failure: String, detail: String) {
        guard state.localFailed(generation: generation, reason: failure) else { return }
        ServalLog.failure(.clipboardSendFailed, detail)
        if pasteIsPending {
            resolvePendingPaste(applied: false, failure: failure)
        } else {
            showOverlay(.failed(failure))
        }
    }

    // MARK: - Host to client

    private func startPolling() {
        pollingTask = Task { [weak self] in
            await self?.runPolling()
        }
    }

    private func runPolling() async {
        var failures = 0
        while !Task.isCancelled, isRunning {
            let cursor = state.pollCursor
            do {
                let event = try await transport.events(after: cursor)
                guard !Task.isCancelled, isRunning else { return }
                failures = 0
                switch event {
                case .idle:
                    continue
                case .cursor(let sequence):
                    state.advanceCursor(to: sequence)
                case .item(let item):
                    receive(item)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, isRunning else { return }
                // An answer that would not decode is not a refusal. The host
                // keeps only its newest item, so asking again picks up the next
                // copy; ending the poll here silenced Windows-to-Mac sync for
                // the rest of the stream, under a message about uploads.
                let undecodable = (error as? ClipboardTransportError) == .invalidPayload
                if !undecodable, let reason = Self.terminalReason(for: error) {
                    ServalLog.failure(.clipboardReceiveFailed,
                                      "host to client poll refused: \(reason)")
                    return
                }
                if undecodable, failures == 0 {
                    ServalLog.failure(.clipboardReceiveFailed,
                                      "host to client poll answer could not be read; asking again")
                }
                let delay = Self.retryDelays[min(failures, Self.retryDelays.count - 1)]
                failures += 1
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
        }
    }

    /// Applies one host item. Internal rather than private so the
    /// synchronization tests can drive a race without a live poll.
    func receive(_ item: ClipboardItem) {
        guard state.acceptsHostItem(sequence: item.sequence) else {
            // An in-flight poll answered with an item older than what is
            // already here. The broker's sequence decides, so this one loses.
            state.advanceCursor(to: item.sequence)
            return
        }
        if item.kind == .refused {
            receiveRefusal(item)
            return
        }
        if item.kind == .rich {
            receiveRich(item)
            return
        }
        if item.kind == .file {
            receiveFile(item)
            return
        }
        // Newer than any rich or file item still being fetched, so that one
        // must not land on top of this text afterwards.
        supersedeDownload()
        let changeCount = pasteboard.write(item.text)
        state.applyHostItem(sequence: item.sequence, changeCount: changeCount)
        ServalLog.event(.clipboardReceived,
                        "host to client text bytes=\(item.byteCount) seq=\(item.sequence) applied")
        // Windows now owns the newest item, so anything a paste was waiting for
        // has been superseded. Send it: the user asked to paste and the text
        // they are about to get is the newest there is.
        resolvePendingPaste(applied: true, from: hostName)
    }

    /// Says why the host would not offer something that was copied.
    ///
    /// The cursor moves and nothing else does. In particular this does **not**
    /// call `applyHostItem`: that means "the newest item came from Windows and
    /// is now on this pasteboard", and it clears `local`. Neither is true here.
    /// Nothing came from Windows, this Mac's pasteboard is untouched, and
    /// clearing `local` would throw away the state of a Mac-to-Windows upload
    /// that happens to be in flight, leaving `pasteIsReady` true for an item
    /// that was never applied.
    ///
    /// The pasteboard is deliberately left alone for the same reason. Whatever
    /// is on it is the user's, the refused copy never replaced it, and wiping
    /// it would turn "that folder was too big" into "and I also lost what I had
    /// copied before".
    private func receiveRefusal(_ item: ClipboardItem) {
        state.advanceCursor(to: item.sequence)
        ServalLog.failure(.clipboardReceiveFailed,
                          "host refused the copy seq=\(item.sequence): \(item.text)")
        // Shown even with Crate switched off. The host only refuses something a
        // person just copied, and "nothing happened" is the exact complaint this
        // answers.
        showOverlay(.failed(item.text), from: hostName)
        // A paste waiting on this is never going to be satisfied by it. The
        // reason goes with it: without one this resolves to "The clipboard did
        // not reach Windows", which is both wrong and the opposite direction.
        resolvePendingPaste(applied: false, failure: item.text, from: hostName)
    }

    /// Fetches a host file and puts it on this Mac's pasteboard.
    ///
    /// The cursor moves first, so a transfer that fails does not leave the poll
    /// asking for the same file forever.
    private func receiveFile(_ item: ClipboardItem) {
        guard let descriptor = item.file, canReceiveFiles else {
            ServalLog.event(.clipboardReceived,
                            "host file ignored: Caracal Crate is not enabled, so this "
                            + "clipboard carries text only")
            state.advanceCursor(to: item.sequence)
            return
        }
        state.advanceCursor(to: item.sequence)
        downloadTask?.cancel()
        downloadTask = Task { [weak self] in
            await self?.runFileDownload(descriptor, sequence: item.sequence)
        }
    }

    /// Fetches every representation of a host copy and puts them all on the
    /// pasteboard at once.
    ///
    /// Eager, where a file is not, and needing no Crate at all: the bytes come
    /// over the clipboard's own blob route and go straight onto the pasteboard.
    private func receiveRich(_ item: ClipboardItem) {
        state.advanceCursor(to: item.sequence)
        guard !item.representations.isEmpty else { return }
        downloadTask?.cancel()
        downloadTask = Task { [weak self] in
            await self?.runRichDownload(item.representations, sequence: item.sequence)
        }
    }

    private func runRichDownload(_ refs: [ClipboardRepresentationRef], sequence: UInt64) async {
        // A task cancelled before it first ran must not empty the pasteboard
        // for an item that was already replaced.
        guard !Task.isCancelled, isRunning else { return }
        // Emptied first, for the same reason the file path empties: what is on
        // the pasteboard now is stale, and a Command-V before the fetch lands
        // would silently paste the previous thing.
        _ = pasteboard.clear()
        let started = ContinuousClock.now
        let total = refs.reduce(UInt64(0)) { $0 + $1.byteCount }
        let label = Self.describe(uti: refs.first?.uti ?? "")

        var carried: [ClipboardRepresentation] = []
        for ref in refs {
            guard !Task.isCancelled, isRunning else { return }
            do {
                var bytes = try await transport.getBlob(id: ref.blobID, byteCount: ref.byteCount)
                if ref.uti == "public.html" {
                    bytes = ClipboardHTML.declaringUTF8(bytes)
                }
                carried.append(ClipboardRepresentation(uti: ref.uti, data: bytes))
            } catch {
                // One representation short is not a partial paste worth making.
                // The application picks which one it wants, so a missing format
                // is a paste that silently does the wrong thing rather than one
                // that fails, and the whole item is dropped instead.
                guard !Task.isCancelled, isRunning else { return }
                ServalLog.failure(.clipboardReceiveFailed,
                                  "host to client \(label) seq=\(sequence): \(ref.uti) "
                                  + "would not transfer: " + Self.logReason(for: error))
                resolvePendingPaste(applied: false,
                                    failure: "What was copied on \(hostName) did not arrive",
                                    from: hostName)
                return
            }
        }

        carried = await withPicturesInside(carried)
        guard !Task.isCancelled, isRunning else { return }

        // An image out of a web page brings HTML that is only an `<img>` of a
        // web address. Notes and TextEdit take HTML first and draw a "?" for it,
        // so when there is an image and the HTML adds no text, the image goes on
        // its own. HTML with words in it stays: that is a paragraph, and its
        // styling is the point.
        if carried.contains(where: { Self.imageTypes.contains($0.uti) }) {
            carried.removeAll { $0.uti == "public.html" && !ClipboardHTML.hasVisibleText($0.data) }
        }

        guard !Task.isCancelled, isRunning else { return }
        guard let changeCount = pasteboard.write(carried) else {
            ServalLog.failure(.clipboardReceiveFailed,
                              "host to client \(label) seq=\(sequence) arrived but could not be "
                              + "put on the pasteboard")
            resolvePendingPaste(applied: false,
                                failure: "What was copied on \(hostName) could not be put on the clipboard",
                                from: hostName)
            return
        }
        state.applyHostItem(sequence: sequence, changeCount: changeCount)
        ServalLog.event(.clipboardReceived,
                        "host to client \(label): \(carried.count) representation(s) "
                        + "bytes=\(total) seq=\(sequence) applied in \(Self.milliseconds(since: started)) ms")
        resolvePendingPaste(applied: true, from: hostName)
    }

    /// Publishes a host file to the pasteboard without fetching it.
    ///
    /// Silent when it works. The paths exist the moment the Crate drive has the
    /// offer, which is well under a second for a file or a folder of any size,
    /// so there is nothing to announce: the copy is on the clipboard by the time
    /// anybody reaches Finder, and Finder's own copy window reports the paste.
    /// The pill appears only for a copy that arrived short or could not be
    /// offered, which are the two outcomes nobody could discover otherwise.
    private func runFileDownload(_ descriptor: CrateFileDescriptor, sequence: UInt64) async {
        guard let offering, !Task.isCancelled, isRunning else { return }

        // Emptied first, and deliberately. Whatever was on the pasteboard
        // before is now stale; leaving it there means a Command-V in the
        // moment before the new item lands pastes the *previous* thing,
        // silently and wrongly.
        _ = pasteboard.clear()
        ServalLog.event(.clipboardReceived,
                        "host to client "
                        + (descriptor.isFolder
                           ? "folder with \(descriptor.entries.count) entr(ies)"
                           : "single file")
                        + ", id=\(descriptor.id) bytes=\(descriptor.byteCount) seq=\(sequence)"
                        + (descriptor.skippedCount > 0
                           ? " skipped=\(descriptor.skippedCount)" : ""))
        if descriptor.skippedCount > 0 {
            ServalLog.failure(.clipboardReceiveFailed,
                              "host to client \(descriptor.id): Windows left out \(descriptor.skippedCount) "
                              + "entr(ies) whose paths this Mac cannot represent; the copy is short")
        }

        let started = ContinuousClock.now
        let urls = await offering.offer(descriptor)
        guard !urls.isEmpty else {
            guard !Task.isCancelled, isRunning else { return }
            ServalLog.failure(.clipboardReceiveFailed,
                              "host to client file bytes=\(descriptor.byteCount) seq=\(sequence) "
                              + "could not be offered")
            // A pending paste reports the failure itself; otherwise nothing
            // else would, and a copy that silently never arrived is the one
            // failure nobody can see.
            if !pasteIsPending { showOverlay(.failed(CrateError.pasteFailedMessage)) }
            resolvePendingPaste(applied: false, failure: CrateError.pasteFailedMessage,
                                fileName: descriptor.name, from: hostName)
            return
        }
        guard !Task.isCancelled, isRunning else { return }

        guard let changeCount = pasteboard.write(filesAt: urls) else {
            ServalLog.failure(.clipboardReceiveFailed,
                              "host to client file seq=\(sequence) was offered but could not be "
                              + "put on the pasteboard")
            // A pending paste reports the failure itself; otherwise nothing
            // else would, and a copy that silently never arrived is the one
            // failure nobody can see.
            if !pasteIsPending { showOverlay(.failed(CrateError.pasteFailedMessage)) }
            resolvePendingPaste(applied: false, failure: CrateError.pasteFailedMessage,
                                fileName: descriptor.name, from: hostName)
            return
        }
        state.applyHostItem(sequence: sequence, changeCount: changeCount)
        ServalLog.event(.clipboardReceived,
                        "host to client file bytes=\(descriptor.byteCount) seq=\(sequence) "
                        + "on the clipboard in \(Self.milliseconds(since: started)) ms, "
                        + "nothing transferred yet")
        if descriptor.skippedCount > 0 {
            showOverlay(.ready, fileName: descriptor.name, from: hostName,
                        itemCount: descriptor.isFolder ? descriptor.entries.count : nil,
                        missingCount: Int(descriptor.skippedCount))
        }
        resolvePendingPaste(applied: true, fileName: descriptor.name, from: hostName)
    }

    // MARK: - Deferred paste

    private func resolvePendingPaste(applied: Bool, failure: String? = nil,
                                     fileName: String? = nil,
                                     from origin: String? = nil) {
        guard pasteIsPending else {
            // Nothing is waiting. A transfer that finishes anyway still updates
            // a visible overlay so it does not sit on "transferring" forever.
            if applied, currentStageIsTransferring {
                showOverlay(.completed, fileName: fileName, from: origin)
            } else if let failure, currentStageIsTransferring {
                showOverlay(.failed(failure))
            }
            return
        }
        pasteIsPending = false
        guard applied else {
            showOverlay(.failed(failure ?? "The clipboard did not reach Windows"))
            return
        }
        showOverlay(.completed, fileName: fileName, from: origin)
        onInjectPaste?()
    }

    // MARK: - Overlay

    private var currentOverlay: ClipboardOverlayState?

    private var currentStageIsTransferring: Bool {
        currentOverlay?.stage == .transferring
    }

    private func showOverlay(_ stage: ClipboardOverlayState.Stage,
                             fraction: Double? = nil, fileName: String? = nil,
                             from origin: String? = nil,
                             itemCount: Int? = nil, missingCount: Int? = nil,
                             doneCount: Int? = nil) {
        overlayCounter += 1
        let overlay = ClipboardOverlayState(id: overlayCounter, stage: stage,
                                            sourceName: origin ?? sourceName,
                                            fraction: fraction, fileName: fileName,
                                            itemCount: itemCount,
                                            missingCount: missingCount,
                                            doneCount: doneCount)
        setOverlay(overlay)
        overlayDismissTask?.cancel()

        guard let after = overlay.dismissAfter else { return }
        overlayDismissTask = Task { [weak self] in
            try? await Task.sleep(for: after)
            guard !Task.isCancelled, let self,
                  currentOverlay?.id == overlay.id else { return }
            setOverlay(nil)
        }
    }

    private func setOverlay(_ overlay: ClipboardOverlayState?) {
        currentOverlay = overlay
        onOverlayChange?(overlay)
    }

    // MARK: - Failure classification

    /// Whether an error means "stop", as opposed to "the network hiccupped".
    ///
    /// Authorization and session errors cannot improve by being asked again:
    /// they mean this client is not the one streaming, or nothing is streaming
    /// at all. Everything else is retried with backoff.
    private static func terminalReason(for error: any Error) -> String? {
        guard let error = error as? ClipboardTransportError else { return nil }
        switch error {
        case .unpaired: return "This PC no longer recognizes this Mac"
        case .notStreamOwner: return "Another client owns the stream on this PC"
        case .noActiveSession: return "The PC is not streaming"
        case .invalidPayload: return "Windows could not represent that text"
        case .serverError, .unreachable: return nil
        }
    }

    /// The failure as the **log** should record it.
    ///
    /// The overlay says one thing for every file failure on purpose; the log
    /// must not, or a corrupted transfer and a refused one become the same
    /// line and the one that matters is invisible.
    private static func logReason(for error: any Error) -> String {
        guard let error = error as? CrateError else { return "\(error)" }
        switch error {
        case .notStreaming: return "stream ended or not the owner"
        case .refused: return "host refused the file"
        case .offerRefused: return "Windows would not take this copy; too many files in one go"
        case .corrupted: return "hash mismatch against the host's source"
        case .malformedResponse: return "host answer could not be read"
        case .unsupportedByHost: return "this Caracal has no such route; the PC needs a matching build"
        case .transportFailed: return "transport failed"
        }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1_000
                   + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}

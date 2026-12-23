import Foundation

/// The clipboard's memory for one desktop session.
///
/// A value type with no I/O in it, so the race, echo, and baseline rules can be
/// tested without a pasteboard, a host, or a stream. The coordinator owns one
/// of these and does nothing to it that is not a method here.
///
/// Everything is memory-only and dies with the session. Nothing is written to
/// disk and nothing survives a reconnect: a stale item from an earlier session
/// carries a sequence from a broker that no longer exists, and applying it
/// would put text nobody copied on one of the two machines.
public struct ClipboardSessionState: Sendable, Equatable {
    /// How far the long poll has read. The host answers only with items past
    /// this, so the client's own uploads are never delivered back to it.
    public private(set) var pollCursor: UInt64 = 0

    /// The highest sequence already reflected on this Mac. A poll that was in
    /// flight when a newer item landed can still answer with an older one; this
    /// is what refuses it.
    public private(set) var appliedSequence: UInt64 = 0

    /// `NSPasteboard.general.changeCount` as of the last thing this session
    /// either saw or wrote. Seeded at start, which is what stops the clipboard
    /// that existed before the stream from being uploaded.
    public private(set) var observedChangeCount: Int = 0

    /// The newest text this Mac copied, and how far it got.
    ///
    /// Nil means the newest item in the session came from Windows, or nothing
    /// has been copied on either side yet. Either way a paste needs no wait.
    public private(set) var local: LocalItem?

    /// Counts local copies. An upload carries the generation it started for and
    /// is discarded on completion if a newer copy has replaced it, which is how
    /// "keep only the latest item" survives two copies in quick succession.
    private var generationCounter = 0

    public struct LocalItem: Sendable, Equatable {
        public var generation: Int
        public var text: String
        public var state: State
        /// Whether the overlay has already named this item.
        ///
        /// One item is announced once. Without this the pill claimed every
        /// paste for the rest of the session, because a local item stays
        /// applied until a *host* item replaces it, and plenty of things never
        /// produce one: copying a file on Windows publishes nothing at all, so
        /// pasting it still said the text had come from the Mac.
        public var announced = false

        public enum State: Sendable, Equatable {
            /// Uploading, or waiting for Windows to take it.
            case sending
            /// Windows has it. A paste can go ahead.
            case applied
            /// It did not get there. A paste must not fall back to whatever
            /// Windows still holds.
            case failed(String)
        }
    }

    public init() {}

    // MARK: - Baseline

    /// Establishes the starting point for both clipboards.
    ///
    /// Neither side is overwritten with what it held before the stream. The
    /// next copy after this is the first thing that travels.
    public mutating func begin(changeCount: Int) {
        self = ClipboardSessionState()
        observedChangeCount = changeCount
    }

    // MARK: - This Mac copied something

    /// Records a new local copy and returns the generation its upload must
    /// carry. Supersedes any earlier local item, applied or not.
    public mutating func beginLocalCopy(text: String, changeCount: Int) -> Int {
        observedChangeCount = changeCount
        generationCounter += 1
        local = LocalItem(generation: generationCounter, text: text, state: .sending)
        return generationCounter
    }

    /// Marks the current item as announced and says whether that was news.
    /// False means the overlay has already spoken for it and should stay down.
    public mutating func announceLocal() -> Bool {
        guard local != nil, local?.announced == false else { return false }
        local?.announced = true
        return true
    }

    /// Whether a change count is news. False for the count this session last
    /// saw or wrote, which is the whole of the echo suppression: a later copy
    /// of identical text still produces a different count and still travels.
    public func isNewChange(_ changeCount: Int) -> Bool {
        changeCount != observedChangeCount
    }

    /// Accepts a change this session is not going to act on, so it is not
    /// re-examined every tick. Used for a non-text copy.
    public mutating func skipChange(_ changeCount: Int) {
        observedChangeCount = changeCount
    }

    /// The host took the local item. Ignored when a newer copy has replaced it.
    @discardableResult
    public mutating func localWasApplied(generation: Int, sequence: UInt64) -> Bool {
        guard local?.generation == generation else { return false }
        local?.state = .applied
        pollCursor = max(pollCursor, sequence)
        appliedSequence = max(appliedSequence, sequence)
        return true
    }

    /// The local item did not reach Windows. Ignored when a newer copy has
    /// replaced it.
    @discardableResult
    public mutating func localFailed(generation: Int, reason: String) -> Bool {
        guard local?.generation == generation else { return false }
        local?.state = .failed(reason)
        return true
    }

    /// Puts a failed local item back in flight for another attempt, with a new
    /// generation so the abandoned attempt cannot resolve it.
    public mutating func retryLocal() -> (generation: Int, text: String)? {
        guard let item = local, case .failed = item.state else { return nil }
        generationCounter += 1
        local = LocalItem(generation: generationCounter, text: item.text,
                          state: .sending, announced: item.announced)
        return (generationCounter, item.text)
    }

    // MARK: - Windows copied something

    /// Whether a host item is newer than everything already reflected here.
    ///
    /// The broker's sequence is the referee. A poll that raced a local upload
    /// and came back with the older of the two is dropped rather than pasted
    /// over the newer one.
    public func acceptsHostItem(sequence: UInt64) -> Bool {
        sequence > appliedSequence
    }

    /// Records that a host item is now on this Mac's pasteboard, with the
    /// change count that write produced so the echo can be suppressed exactly.
    public mutating func applyHostItem(sequence: UInt64, changeCount: Int) {
        appliedSequence = max(appliedSequence, sequence)
        pollCursor = max(pollCursor, sequence)
        observedChangeCount = changeCount
        // The newest item now came from Windows, so there is nothing local left
        // for a paste to wait on.
        local = nil
    }

    /// Moves the poll cursor past an item this client produced, or past a
    /// payload kind this build does not understand.
    public mutating func advanceCursor(to sequence: UInt64) {
        pollCursor = max(pollCursor, sequence)
    }

    // MARK: - Paste readiness

    /// Whether the host already holds the item a paste would use.
    ///
    /// True when the newest item came from Windows, and true when the newest
    /// local copy has been acknowledged. Only an unfinished or failed local
    /// copy makes a paste wait.
    public var pasteIsReady: Bool {
        guard let local else { return true }
        return local.state == .applied
    }
}

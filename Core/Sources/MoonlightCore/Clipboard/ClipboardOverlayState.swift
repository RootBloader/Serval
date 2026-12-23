import Foundation

/// What the stream's clipboard overlay is saying right now.
///
/// Presentation only: no item id, no sequence, no route name, nothing from the
/// wire. The overlay tells somebody that the text they just copied on this Mac
/// is on its way into Windows, and whether it got there.
public struct ClipboardOverlayState: Sendable, Equatable, Identifiable {
    public enum Stage: Sendable, Equatable {
        /// A copied file is on the other side's clipboard and has cost nothing
        /// yet. Its bytes cross when, and only when, it is pasted.
        case ready
        /// The item is uploading, or Windows has not taken it yet.
        case transferring
        /// Windows has it. Shown briefly, including when the copy had already
        /// landed before the paste was pressed.
        case completed
        /// The item could not be applied, with the concrete reason.
        case failed(String)
    }

    /// New for every appearance, so a second paste re-animates rather than
    /// reusing a pill that is already fading.
    public let id: Int
    public var stage: Stage
    /// Where the item being pasted came **from**, as the user knows that
    /// machine.
    ///
    /// Not always this Mac: one name used in both directions would announce a
    /// file copied on Windows as coming from the Mac. Whoever sends fills this
    /// in.
    public var sourceName: String
    /// How far a file transfer has got, 0 to 1. Nil for text, which is over
    /// before a progress bar could be read.
    public var fraction: Double?
    /// The file being moved, when one is. Text has nothing to name.
    public var fileName: String?
    /// How many things a folder holds. Nil for a single file, which is one.
    ///
    /// Worth saying because a folder and a file look identical in a pill that
    /// only names them, and the difference is the whole reason a paste might take
    /// a while.
    public var itemCount: Int?
    /// How many entries the other side could not take.
    ///
    /// Nonzero when a path was too long or too deeply nested for Windows to
    /// represent. The folder still arrives, and saying nothing would mean it
    /// arrives quietly incomplete — which is the one outcome nobody could
    /// discover for themselves.
    public var missingCount: Int?
    /// How many of a set's entries are done, for "3 of 77".
    public var doneCount: Int?

    public init(id: Int, stage: Stage, sourceName: String,
                fraction: Double? = nil, fileName: String? = nil,
                itemCount: Int? = nil, missingCount: Int? = nil,
                doneCount: Int? = nil) {
        self.id = id
        self.stage = stage
        self.sourceName = sourceName
        self.fraction = fraction
        self.fileName = fileName
        self.itemCount = itemCount
        self.missingCount = missingCount
        self.doneCount = doneCount
    }

    /// "Project (24 items)" for a folder, "notes.txt" for a file.
    private var named: String? {
        guard let fileName else { return nil }
        guard let itemCount, itemCount > 1 else { return fileName }
        return "\(fileName) (\(itemCount) items)"
    }

    /// The one line drawn in the pill.
    public var message: String {
        switch stage {
        // Deliberately not "Pasting". Nothing is being pasted and nothing has
        // been transferred; the file is merely available, and saying otherwise
        // was the old bug in a new place.
        case .ready:
            // A copy from Windows is announced only when it arrived short, so
            // this is the one place that says so.
            if let missingCount, missingCount > 0 {
                let plural = missingCount == 1 ? "item" : "items"
                return named.map { "\($0) ready to paste, but \(missingCount) \(plural) would not fit" }
                    ?? "Ready to paste, but \(missingCount) \(plural) would not fit"
            }
            return named.map { "\($0) ready to paste" } ?? "Ready to paste"
        case .transferring:
            // "3 of 77" alongside the bar, because a fraction alone does not say
            // whether a folder is nearly done or barely started on one big file.
            if let itemCount, itemCount > 1, let doneCount, let fileName {
                return "Pasting \(fileName), \(doneCount + 1) of \(itemCount)"
            }
            if let named {
                return "Pasting \(named) from \(sourceName)"
            }
            return "Pasting from \(sourceName)"
        // Its own wording, which it did not have. It shared "Pasting …" with
        // `transferring`, so a finished paste and a running one read the same and
        // the pill never actually said it was done.
        case .completed:
            if let missingCount, missingCount > 0 {
                let plural = missingCount == 1 ? "item" : "items"
                return named.map { "Pasted \($0), but \(missingCount) \(plural) would not fit" }
                    ?? "Pasted, but \(missingCount) \(plural) would not fit"
            }
            return named.map { "Pasted \($0)" } ?? "Pasted"
        case .failed(let reason):
            return reason
        }
    }

    /// How long the pill stays up once it has stopped changing. A transferring
    /// pill has no timer; it leaves when the transfer resolves.
    public var dismissAfter: Duration? {
        switch stage {
        case .ready: missingCount ?? 0 > 0 ? .seconds(5) : .seconds(3)
        case .transferring: nil
        // A file that took a while deserves a beat longer than a paste that
        // was over before the pill finished appearing.
        case .completed: fileName == nil ? .milliseconds(900) : .seconds(2)
        case .failed: .seconds(4)
        }
    }
}

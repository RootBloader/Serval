import AppKit
import Foundation

/// One way of representing what was copied, carried verbatim.
///
/// A single Command-C puts the same content on the pasteboard several times
/// over: a screenshot is PNG and TIFF, a paragraph dragged out of a browser is
/// RTF and HTML and plain text, an image copied from Preview may be PDF as well.
/// Which one the receiving application takes is its own decision, so carrying
/// only one of them decides for it — and decides wrong for half of them.
///
/// The bytes are never decoded, re-encoded, or inspected. A JPEG crosses as the
/// JPEG that was copied and arrives byte-identical, which is the whole of "no
/// conversion": there is no format this understands and therefore no format it
/// can get wrong.
public struct ClipboardRepresentation: Sendable, Hashable {
    /// The macOS uniform type identifier, which is what the wire carries. The
    /// Windows side maps it to a clipboard format at each end rather than the
    /// wire naming one platform's formats.
    public var uti: String
    public var data: Data

    public init(uti: String, data: Data) {
        self.uti = uti
        self.data = data
    }
}

/// Observation and writing of this Mac's pasteboard, behind one seam.
///
/// macOS posts no notification when the pasteboard changes, so the only way to
/// notice a copy is to read `changeCount` on a timer. Everything about that is
/// isolated here: the coordinator asks for a count and a string and never
/// touches `NSPasteboard` itself, which is also what lets the synchronization
/// tests run with no window server.
@MainActor
public protocol ClipboardPasteboard: AnyObject {
    /// A counter macOS bumps once per declaration. Cheap to read, and the only
    /// thing sampled on the polling cadence.
    var changeCount: Int { get }

    /// Whether the current change is another device's Universal Clipboard
    /// promise rather than something copied on this Mac.
    ///
    /// Answered from the declared types alone, and that restraint is the whole
    /// point: reading any *data* off such a pasteboard is what makes macOS
    /// pull the other device's clipboard over the air, system bezel and all.
    /// The sampler asks this first and leaves the data unread until a paste
    /// chord actually wants it.
    func carriesRemotePromise() -> Bool

    /// The plain text on the pasteboard, or nil when this change was not text.
    ///
    /// Nil is not an error and not an empty clipboard: a copied file, image, or
    /// private type reads as nil here and is ignored, which is what keeps a
    /// non-text change on one machine from clearing the other machine's text.
    func text() -> String?

    /// Replaces the pasteboard with `text` and returns the change count the
    /// write produced, so exactly that one count can be suppressed.
    @discardableResult
    func write(_ text: String) -> Int

    /// Every file and folder on the pasteboard, in the order it lists them.
    /// Empty when this change was not files.
    func fileURLs() -> [URL]

    /// Replaces the pasteboard with a file reference.
    ///
    /// - Returns: the change count the write produced, or **nil if the write
    ///   failed**. That case is not theoretical: a URL a sandboxed app cannot
    ///   read, or one that does not exist yet, is accepted locally and reaches
    ///   no other process, so the app reads its own write back happily while
    ///   every other process sees an empty pasteboard. Discarding this answer
    ///   is how "Ready to paste" ended up over a clipboard with nothing in it.
    @discardableResult
    func write(filesAt urls: [URL]) -> Int?

    /// Every representation of this copy worth carrying, richest first.
    ///
    /// Empty means there is nothing here but plain text, or nothing at all —
    /// either way the text path handles it and this one stays out of the way.
    func representations() -> [ClipboardRepresentation]

    /// Puts every representation back on the pasteboard as **one** item.
    ///
    /// One item and one write, which matters more than it looks: each write
    /// bumps the change count, and a second bump is read back as a fresh local
    /// copy and sent straight back to the machine it came from.
    @discardableResult
    func write(_ representations: [ClipboardRepresentation]) -> Int?

    /// Empties the pasteboard and returns the change count that produced.
    ///
    /// Used for one thing: a file copied on Windows is offered lazily, and
    /// there is a short window between the copy arriving and its URL becoming
    /// available. Leaving the previous contents in place through that window
    /// means a Command-V lands *the last thing copied* — silently pasting
    /// something nobody asked for, which is worse than pasting nothing.
    @discardableResult
    func clear() -> Int
}

/// `NSPasteboard.general`.
@MainActor
public final class SystemClipboardPasteboard: ClipboardPasteboard {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int { pasteboard.changeCount }

    /// The flavor macOS stamps on a pasteboard whose content is promised from
    /// another device. Undocumented, but it is also what keeps a received
    /// Universal Clipboard item from being advertised straight back, and
    /// clipboard managers key off the same string to avoid this exact pull.
    private static let remotePromise =
        NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")

    public func carriesRemotePromise() -> Bool {
        pasteboard.types?.contains(Self.remotePromise) == true
    }

    public func text() -> String? {
        // Ask whether plain text is on offer before reading it. Reading blind
        // turns some non-text declarations into a string (a copied file can
        // carry its URL as text), and uploading that would replace the Windows
        // clipboard with a path nobody copied.
        guard pasteboard.availableType(from: [.string]) != nil else { return nil }
        return pasteboard.string(forType: .string)
    }

    @discardableResult
    public func write(_ text: String) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard.changeCount
    }

    public func fileURLs() -> [URL] {
        guard pasteboard.availableType(from: [.fileURL]) != nil else { return [] }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL]
        // Everything selected, in the order the pasteboard lists it. This used
        // to demand exactly one and ignore the rest — which meant selecting two
        // files did nothing at all, and the log could only say the copy had been
        // ignored.
        //
        // Directories are allowed: a bundle *is* a directory, so rejecting
        // directories would reject every bundle. Existence is still checked,
        // because a pasteboard can name something that has since been deleted.
        return (urls ?? []).filter {
            $0.isFileURL && FileManager.default.fileExists(atPath: $0.path)
        }
    }

    @discardableResult
    public func write(filesAt urls: [URL]) -> Int? {
        pasteboard.clearContents()
        guard !urls.isEmpty,
              pasteboard.writeObjects(urls.map { $0 as NSURL }) else { return nil }
        return pasteboard.changeCount
    }

    /// What is carried, richest first, and nothing else.
    ///
    /// An allowlist rather than "whatever the item declares", for two reasons
    /// that both cost real money. A pasteboard item routinely carries private
    /// blobs — `dyn.*`, WebKit's custom archive, iWork's own encoding — that no
    /// Windows application can read and that run to megabytes; sending them
    /// eagerly would put that on the network at every Command-C. And the order
    /// here is a decision this side gets to make once, rather than inheriting
    /// whatever order an application happened to declare.
    ///
    /// Richest first; plain text is last because it is the fallback every
    /// application can take and none should prefer.
    ///
    /// Only types Windows has a clipboard format for. Flattened RTFD and PDF
    /// used to go too, and Caracal has nothing to put them in, so they were
    /// megabytes sent to be thrown away.
    private static let carried = [
        "public.rtf",
        "public.html",
        "public.png",
        "public.tiff",
        "public.jpeg",
        "public.heic",
        "public.utf8-plain-text"
    ]

    /// Plain text alone is not a rich copy. It is the text path's, and taking it
    /// here would route every ordinary Command-C through the blob routes for
    /// no gain whatever.
    private static let plainText = "public.utf8-plain-text"

    public func representations() -> [ClipboardRepresentation] {
        guard let item = pasteboard.pasteboardItems?.first else { return [] }
        var found: [ClipboardRepresentation] = []
        for uti in Self.carried {
            let type = NSPasteboard.PasteboardType(rawValue: uti)
            // Asked before reading, the same way `text()` asks. A promised type
            // is declared and answers nil until somebody claims it, and a
            // representation with no bytes is worse than an absent one: it
            // arrives as an empty file the other side will happily paste.
            guard item.availableType(from: [type]) != nil,
                  let data = item.data(forType: type),
                  !data.isEmpty else { continue }
            found.append(ClipboardRepresentation(uti: uti, data: data))
        }
        // Nothing but plain text is the text path's business, not this one's.
        if found.count == 1, found[0].uti == Self.plainText { return [] }
        return found
    }

    @discardableResult
    public func write(_ representations: [ClipboardRepresentation]) -> Int? {
        guard !representations.isEmpty else { return nil }
        let item = NSPasteboardItem()
        for representation in representations {
            item.setData(representation.data,
                         forType: NSPasteboard.PasteboardType(rawValue: representation.uti))
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { return nil }
        return pasteboard.changeCount
    }

    @discardableResult
    public func clear() -> Int {
        pasteboard.clearContents()
        return pasteboard.changeCount
    }
}

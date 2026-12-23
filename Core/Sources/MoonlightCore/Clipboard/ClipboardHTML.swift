import AppKit
import Foundation

/// The two things HTML needs on its way across, and nothing more.
///
/// Windows' "HTML Format" is UTF-8 by definition. A Mac pasteboard's
/// `public.html` usually is too, but nothing requires it, and an application
/// that writes UTF-16 would arrive on Windows as every other byte a NUL. And
/// in the other direction, HTML from Windows rarely says what it is encoded
/// in, which leaves AppKit's importer to guess, and it guesses Latin-1: every
/// accented letter arrives as two.
public enum ClipboardHTML {
    /// The HTML as UTF-8: UTF-16 with a byte order mark is converted, anything
    /// else passes through untouched.
    public static func utf8(_ data: Data) -> Data {
        let bytes = [UInt8](data.prefix(2))
        guard bytes.count == 2,
              (bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF),
              let text = String(data: data, encoding: .utf16) else {
            return data
        }
        return Data(text.utf8)
    }

    /// Whether HTML shows any text, as opposed to only images and markup.
    ///
    /// An image copied out of a web page comes with HTML that is nothing but
    /// `<img src="https://…">`. Notes and TextEdit take HTML before an image,
    /// cannot load that address, and draw a "?" where the picture should be.
    public static func hasVisibleText(_ data: Data) -> Bool {
        var html = String(decoding: data, as: UTF8.self)
        for pattern in [#"(?is)<!--.*?-->"#, #"(?is)<head\b.*?</head>"#,
                        #"(?is)<style\b.*?</style>"#, #"(?is)<script\b.*?</script>"#,
                        #"(?s)<[^>]*>"#, #"&(nbsp|#160|#xa0);"#] {
            html = html.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The `src` of every `<img>`, as written in the HTML.
    public static func imageSources(in html: String) -> [String] {
        imageSourceMatches(in: html).map { (html as NSString).substring(with: $0) }
    }

    /// The ranges of every `<img>` `src` value, in order.
    private static func imageSourceMatches(in html: String) -> [NSRange] {
        // `src` on its own, not the end of `data-src`, which lazy-loading pages
        // use for a picture that is not the one shown.
        let pattern = #"(?i)<img\b[^>]*?(?<![\w-])src\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: html, range: NSRange(location: 0, length: (html as NSString).length))
            .compactMap { match in
                [1, 2].map { match.range(at: $0) }.first { $0.location != NSNotFound }
            }
    }

    /// The HTML with each named image source replaced by a `data:` URL of its
    /// bytes, so the picture travels inside the markup instead of being a
    /// reference nothing on this Mac can follow.
    public static func inlining(_ html: String, _ images: [String: InlineImage]) -> String {
        let text = NSMutableString(string: html)
        for range in imageSourceMatches(in: html).reversed() {
            let source = text.substring(with: range)
            guard let image = images[source] else { continue }
            text.replaceCharacters(in: range,
                                   with: "data:\(image.mime);base64,\(image.data.base64EncodedString())")
        }
        return text as String
    }

    /// One picture's bytes and type, for ``inlining(_:_:)``.
    public struct InlineImage: Sendable, Equatable {
        public var data: Data
        public var mime: String

        public init(data: Data, mime: String) {
            self.data = data
            self.mime = mime
        }
    }

    /// The image type of some bytes, from their signature, or nil for bytes
    /// that are not a picture a Mac can show.
    public static func imageMIME(of data: Data) -> String? {
        let head = [UInt8](data.prefix(12))
        func starts(_ bytes: [UInt8]) -> Bool { head.starts(with: bytes) }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if starts([0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if head.count >= 12, starts([0x52, 0x49, 0x46, 0x46]), Array(head[8 ..< 12]) == [0x57, 0x45, 0x42, 0x50] {
            return "image/webp"
        }
        if starts([0x42, 0x4D]) { return "image/bmp" }
        return nil
    }

    /// Seconds the app gives AppKit to read a copy's HTML.
    public static let rtfdTimeout: TimeInterval = 3

    /// The HTML as flat RTFD, the rich text with embedded pictures that
    /// TextEdit and Notes read first, or nil when AppKit cannot read it.
    ///
    /// This is what Safari puts beside its HTML when a selection has pictures
    /// in it. Main actor, because AppKit's HTML reader requires it.
    ///
    /// The reader loads every picture the HTML still names by address, on the
    /// main thread, and waits out AppKit's default timeout when one is slow.
    /// Pictures that could not be fetched earlier (SVG, AVIF, anything behind a
    /// login) are still named, so the wait is capped at `timeout`
    /// (`NSTimeoutDocumentOption`, in AppKit's `NSAttributedString.h`).
    @MainActor
    public static func rtfd(fromHTML data: Data, timeout: TimeInterval) -> Data? {
        guard let text = try? NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.html,
                      .characterEncoding: String.Encoding.utf8.rawValue,
                      .timeout: timeout],
            documentAttributes: nil),
            text.length > 0 else { return nil }
        return text.rtfd(from: NSRange(location: 0, length: text.length), documentAttributes: [:])
    }

    /// UTF-8 HTML that says so, for applications that would otherwise guess.
    /// A document that already names a charset is left alone.
    public static func declaringUTF8(_ data: Data) -> Data {
        let head = String(decoding: data.prefix(1024), as: UTF8.self).lowercased()
        guard !head.contains("charset") else { return data }
        return Data(#"<meta charset="utf-8">"#.utf8) + data
    }
}

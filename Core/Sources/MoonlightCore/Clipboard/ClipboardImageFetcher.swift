import Foundation

/// Downloads the web pictures a copied page refers to, so they can travel
/// inside it.
///
/// HTML copied out of a browser on Windows names its pictures by address and
/// carries none of them. A Windows application fetches them itself; a Mac rich
/// text reader will not, and draws a "?" in their place. So they are fetched
/// here, once, as the copy arrives, and inlined.
public enum ClipboardImageFetcher {
    /// One picture, or nil when it could not be had.
    public typealias Fetch = @Sendable (URL) async -> ClipboardHTML.InlineImage?

    /// At most this many pictures from one copy.
    static let maxImages = 32
    /// Nothing larger than this is inlined.
    static let maxBytesEach = 16 * 1024 * 1024
    /// Nor more than this across one copy.
    static let maxBytesTotal = 32 * 1024 * 1024

    /// An ephemeral session: no cookies, no cache, nothing of anybody's
    /// browsing sent along with the request.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration)
    }()

    /// The web, over HTTP or HTTPS only.
    public static let web: Fetch = { url in
        guard url.scheme == "http" || url.scheme == "https",
              let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode),
              data.count <= maxBytesEach,
              let mime = ClipboardHTML.imageMIME(of: data) else { return nil }
        return ClipboardHTML.InlineImage(data: data, mime: mime)
    }

    /// Fetches the web sources among `sources` at once, and returns what
    /// arrived, keyed by the source as the HTML wrote it.
    static func fetch(_ sources: [String], with fetch: @escaping Fetch) async -> [String: ClipboardHTML.InlineImage] {
        var seen: Set<String> = []
        let wanted = sources.filter { seen.insert($0).inserted }
            .filter { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }
            .prefix(maxImages)
        return await withTaskGroup(of: (String, ClipboardHTML.InlineImage?).self) { group in
            for source in wanted {
                // Attribute values arrive HTML-escaped; the address does not.
                guard let url = URL(string: source.replacingOccurrences(of: "&amp;", with: "&")) else { continue }
                group.addTask { (source, await fetch(url)) }
            }
            var found: [String: ClipboardHTML.InlineImage] = [:]
            var total = 0
            for await (source, image) in group {
                guard let image, total + image.data.count <= maxBytesTotal else { continue }
                found[source] = image
                total += image.data.count
            }
            return found
        }
    }
}

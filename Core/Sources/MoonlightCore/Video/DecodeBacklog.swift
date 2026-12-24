/// Tells a burst of frames the decoder will clear from a backlog it won't.
///
/// Frames that were held up arrive together. After a 25 ms pause at 240 fps,
/// six land within a few milliseconds, and a decoder that's fast enough for the
/// stream works through them. Refusing one breaks the reference chain, so
/// nothing new can be shown until the host sends a whole new picture. That
/// costs more than the wait did.
///
/// A decoder that can't keep up never clears its queue, and each waiting frame
/// adds delay between the mouse and the picture. That queue is worth a refusal.
struct DecodeBacklog {
    /// Asynchronous decoding normally keeps one or two frames in the decoder.
    static let fullDepth = 3
    /// How long a full queue has to get shorter before a frame is refused.
    static let timeToShrink: UInt64 = 50_000_000
    /// Refused at once at this depth, so no frame waits behind more than
    /// eight others.
    static let deepest = 9

    private struct Full {
        var since: UInt64
        var deepest: Int
    }

    private var full: Full?

    /// Whether to refuse a frame arriving at `now`, in nanoseconds, with
    /// `depth` frames still in the decoder.
    mutating func refusesFrame(depth: Int, at now: UInt64) -> Bool {
        guard depth >= Self.fullDepth else {
            full = nil
            return false
        }
        // The frame that arrives after a refusal is the new picture, so it
        // starts with the full time.
        guard depth < Self.deepest else {
            full = nil
            return true
        }
        guard let current = full else {
            full = Full(since: now, deepest: depth)
            return false
        }
        guard now - current.since >= Self.timeToShrink else {
            full?.deepest = max(current.deepest, depth)
            return false
        }
        guard depth < current.deepest else {
            full = nil
            return true
        }
        full = Full(since: now, deepest: depth)
        return false
    }
}

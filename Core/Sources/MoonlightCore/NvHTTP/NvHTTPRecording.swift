import Foundation

/// Receives every request an ``NvHTTPClient`` makes, with whatever came back.
///
/// A pairing against a real Sunshine or GFE host is the only source of a
/// genuine transcript, and a transcript is what turns the pairing tests from
/// synthetic vectors into fixtures recorded off real hardware. It is also the
/// fastest way to see why a real handshake failed, since the failing step's raw
/// XML is the evidence.
///
/// A recorder sees the PIN-derived challenge material for the session it
/// records. The PIN is single-use and dies with the pairing, but the client
/// certificate is in there, so a transcript is not something to publish
/// without reading it first.
public protocol NvHTTPRecording: Sendable {
    /// - Parameters:
    ///   - request: Full URL, query included.
    ///   - status: HTTP status, or nil when the request never got a response.
    ///   - body: Raw response bytes, or nil on a transport failure.
    ///   - failure: Transport error description, when there was one.
    func record(request: URL, status: Int?, body: Data?, failure: String?)
}

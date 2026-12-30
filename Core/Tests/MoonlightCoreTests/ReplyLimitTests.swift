import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

/// How much of a reply the client will hold, and that it goes nowhere a
/// redirect points. Every request here crosses a real TLS connection.
@Suite(.timeLimit(.minutes(1))) struct ReplyLimitTests {

    // MARK: - Replies past the limit

    @Test(arguments: [
        // The length alone is enough to refuse: only one byte is ever sent.
        LoopbackHost.Reply.Body.promised(ReplyLimit.standard + 1),
        .promised(1 << 40),
        .unsized(Data(count: ReplyLimit.standard + 1)),
        .endless
    ])
    func anOversizedReplyIsDropped(body: LoopbackHost.Reply.Body) async throws {
        let host = try await LoopbackHost { _ in .init(body: body) }
        let client = client(of: host)

        do {
            _ = try await client.serverInfo()
            Issue.record("expected a throw")
        } catch NvHTTPError.replyTooLarge(let limit) {
            #expect(limit == ReplyLimit.standard)
        }
        // The same reply on the bulk session.
        await #expect(throws: CrateError.malformedResponse) {
            _ = try await client.crateGet(id: "c-1", offset: 0, length: CrateProtocol.maxRangeBytes / 64)
        }
        await #expect(throws: ClipboardTransportError.invalidPayload) {
            _ = try await client.getClipboardBlob(id: "b-1", byteCount: 1000)
        }
    }

    @Test func aRangeMayNotRunPastWhatWasAskedFor() async throws {
        let host = try await LoopbackHost { _ in .init(body: .unsized(Data(count: 11))) }
        await #expect(throws: CrateError.malformedResponse) {
            _ = try await client(of: host).crateGet(id: "c-1", offset: 0, length: 10)
        }
    }

    /// The host names this size, so it can't be the only bound.
    @Test func aBlobIsHeldToTheClipboardsOwnCeiling() async throws {
        let host = try await LoopbackHost { _ in .init(body: .endless) }
        await #expect(throws: ClipboardTransportError.invalidPayload) {
            _ = try await client(of: host).getClipboardBlob(id: "b-1", byteCount: .max)
        }
    }

    /// The refusal is longer than the byte that was asked for, and it's what
    /// says why.
    @Test func aRefusedRangeStillReportsItsStatus() async throws {
        let host = try await LoopbackHost { _ in
            .init(status: 409, body: .sized(Data(#"{"error":"no_active_session"}"#.utf8)))
        }
        await #expect(throws: CrateError.notStreaming) {
            _ = try await client(of: host).crateGet(id: "c-1", offset: 0, length: 1)
        }
    }

    // MARK: - The largest replies a host sends

    @Test(arguments: [true, false])
    func theLargestRangeArrivesWhole(hasLength: Bool) async throws {
        // 128 blocks, each filled with its own number, so a misplaced one shows.
        let block = CrateProtocol.maxRangeBytes / 128
        let range = (0 ..< 128).reduce(into: Data()) { $0.append(Data(repeating: $1, count: block)) }
        let host = try await LoopbackHost { _ in
            .init(body: hasLength ? .sized(range) : .unsized(range))
        }
        let received = try await client(of: host).crateGet(id: "c-1", offset: 0, length: range.count)
        #expect(received == range)
    }

    @Test func theLargestClipboardBlobArrivesWhole() async throws {
        let blob = Data(repeating: 0xA5, count: ClipboardProtocol.maxRichBytes)
        let host = try await LoopbackHost { _ in .init(body: .sized(blob)) }
        let received = try await client(of: host).getClipboardBlob(id: "b-1", byteCount: UInt64(blob.count))
        #expect(received == blob)
    }

    /// 12,000 entries, each with the longest path Windows takes in its widest
    /// UTF-8 form and the largest size Caracal accepts.
    @Test func theLargestFolderOfferArrivesWhole() async throws {
        let count = CrateProtocol.maxEntriesToHost
        let listed = (0 ..< count).map { Self.manifestEntry(number: $0) }
        let answer = Data(#"{"id":"s-1","name":"folder","entries":[\#(listed.joined(separator: ","))]}"#.utf8)
        #expect(answer.count > ReplyLimit.standard)
        let host = try await LoopbackHost { _ in .init(body: .sized(answer)) }

        let offer = try await client(of: host).crateOfferSet(
            name: "folder", entries: (0 ..< count).map { ("\($0)", 1, false) })
        #expect(offer.entries.count == count)
    }

    /// The poll's limit is set by a 250,000-entry manifest, which rests on no
    /// entry needing more than its share.
    @Test func aManifestEntryFitsItsShare() {
        let entry = Self.manifestEntry(number: CrateProtocol.maxEntriesFromHost)
        let share = (ReplyLimit.clipboardEvent - ReplyLimit.standard) / CrateProtocol.maxEntriesFromHost
        #expect(entry.utf8.count + 1 <= share)
    }

    /// 2 MiB is the most text Caracal's pipe carries.
    @Test func theLongestCopiedTextArrivesWhole() async throws {
        let text = String(repeating: "serval ", count: 2 * 1024 * 1024 / 7)
        let item = ClipboardItem(id: "i-1", origin: .host, sequence: 7,
                                 byteCount: text.utf8.count, text: text)
        let body = try JSONEncoder().encode(item)
        let host = try await LoopbackHost { _ in .init(body: .sized(body)) }
        #expect(try await client(of: host).clipboardEvents(after: 6) == .item(item))
    }

    // MARK: - Redirects

    @Test(arguments: [301, 302, 307, 308])
    func aRedirectIsNotFollowed(status: Int) async throws {
        let elsewhere = try await LoopbackHost { _ in .init(body: .sized(Data(count: 10))) }
        let target = "https://127.0.0.1:\(elsewhere.port)/elsewhere"
        let host = try await LoopbackHost { _ in .init(status: status, location: target) }
        // No pin, as during pairing, so nothing but the redirect rule stops it.
        let client = NvHTTPClient(address: host.address, credentials: nil, pinnedServerCertDER: nil)

        for request in [client.launch, client.resume] {
            do {
                _ = try await request(StreamKeyPrivacyTests.launchQuery)
                Issue.record("expected a throw")
            } catch NvHTTPError.serverError(let code, _) {
                #expect(code == status)
            }
        }
        await #expect(throws: CrateError.transportFailed) {
            _ = try await client.crateGet(id: "c-1", offset: 0, length: 10)
        }
        await #expect(throws: ClipboardTransportError.serverError(code: status)) {
            _ = try await client.getClipboardBlob(id: "b-1", byteCount: 10)
        }
        #expect(host.requests.withLock { $0.count } == 4)
        #expect(elsewhere.requests.withLock { $0 } == [])
    }

    // MARK: - What the session already did

    @Test func thePinAndTheClientCertificateStillApply() async throws {
        let host = try await LoopbackHost(asksForClientCertificate: true) { _ in
            .init(body: .sized(Data(NvHTTPEndpointTests.serverInfo.utf8)))
        }
        let credentials = try TestIdentity.client.get()
        let paired = NvHTTPClient(address: host.address, credentials: credentials,
                                  pinnedServerCertDER: host.certificateDER)
        _ = try await paired.serverInfo()
        #expect(host.clientCertificate.withLock { $0 } == credentials.certificateDER)

        let mispinned = NvHTTPClient(address: host.address, credentials: credentials,
                                     pinnedServerCertDER: credentials.certificateDER)
        do {
            _ = try await mispinned.serverInfo()
            Issue.record("expected a throw")
        } catch NvHTTPError.certificateRejected {}
    }

    /// A stream that ends cancels its poll, before or after it's on the wire.
    @Test(arguments: [true, false])
    func aCancelledPollEnds(beforeItStarts: Bool) async throws {
        let host = try await LoopbackHost { _ in .init(body: .promised(10)) }
        let client = client(of: host)
        let poll = Task {
            if beforeItStarts { while !Task.isCancelled { await Task.yield() } }
            return try await client.clipboardEvents(after: 0)
        }
        if !beforeItStarts {
            while host.requests.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        }
        poll.cancel()
        await #expect(throws: CancellationError.self) { _ = try await poll.value }
    }

    // MARK: - Helpers

    private func client(of host: LoopbackHost) -> NvHTTPClient {
        NvHTTPClient(address: host.address, credentials: nil, pinnedServerCertDER: host.certificateDER)
    }

    private static func manifestEntry(number: Int) -> String {
        let path = String(repeating: "\u{6F22}", count: 259)
        return #"{"id":"c-\#(number)","path":"\#(path)","size":\#(64 * 1024 * 1024 * 1024)}"#
    }
}

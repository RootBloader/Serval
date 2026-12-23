import Foundation
import Testing
@testable import MoonlightCore

/// What a refused copy says, and to whom.
///
/// Three separate bugs met here, and all three were about a real reason being
/// available and then thrown away: the host says why it refused, the host says
/// how much it dropped, and Serval said neither.
@Suite struct CrateRefusalTests {
    /// 409 is two answers with opposite meanings, and only the body separates
    /// them. Reporting "15447 entries, this pipe carries 12000" as "stream ended
    /// or not the owner" sent somebody after the network while the stream was
    /// healthy.
    @Test func aRefusedOfferIsNotReportedAsALostStream() throws {
        let refused = Data(#"{"error":"offer_refused"}"#.utf8)
        #expect(throws: CrateError.offerRefused) {
            try NvHTTPClient.mapCrateOfferStatus(409, refused)
        }
    }

    @Test func aSessionGate409IsStillALostStream() throws {
        let noSession = Data(#"{"error":"no_active_session"}"#.utf8)
        #expect(throws: CrateError.notStreaming) {
            try NvHTTPClient.mapCrateOfferStatus(409, noSession)
        }
    }

    /// An older Caracal, or a body that is not JSON at all, keeps the answer the
    /// status alone used to give rather than becoming a decode failure.
    @Test func a409WithNoReadableBodyKeepsTheOldMeaning() throws {
        #expect(throws: CrateError.notStreaming) {
            try NvHTTPClient.mapCrateOfferStatus(409, Data("not json".utf8))
        }
    }

    /// Every other refusal leaves exactly one thing to do, which is try again.
    /// This one does not: the same folder will be refused identically, and the
    /// person needs to be told to copy less of it.
    @Test func aCopyRefusedForItsSizeSaysSoRatherThanSayingTryAgain() {
        let message = CrateError.offerRefused.overlayMessage
        #expect(message != CrateError.pasteFailedMessage)
        #expect(message.contains("\(CrateProtocol.maxEntriesToHost)"))
        #expect(CrateError.refused.overlayMessage == CrateError.pasteFailedMessage)
    }

    /// A refusal the host has already decided cannot be talked out of.
    @Test func aRefusedOfferIsNotRetried() {
        #expect(CrateError.offerRefused.isWorthRetrying == false)
    }

    /// The two directions carry different numbers, and one of them standing in
    /// for both is what let Serval offer sets the host could only refuse.
    @Test func theOutgoingCapIsTheOneWindowsActuallyEnforces() {
        #expect(CrateProtocol.maxEntriesToHost == 12_000)
        #expect(CrateProtocol.maxEntriesFromHost == 250_000)
        #expect(CrateProtocol.maxEntriesToHost < CrateProtocol.maxEntriesFromHost)
    }

    /// A folder arriving short has to arrive saying so.
    @Test func aShortFolderCarriesItsDroppedCount() throws {
        let wire = Data(#"""
        {"id":"i-1","origin":"host","sequence":1,"kind":"file","byteCount":128,
         "crateId":"s-1","name":"LALW","skipped":8088,
         "entries":[{"path":"LALW","directory":true},
                    {"path":"LALW/a.txt","id":"h-1","size":128}]}
        """#.utf8)
        let item = try JSONDecoder().decode(ClipboardItem.self, from: wire)
        let file = try #require(item.file)
        #expect(file.skippedCount == 8088)
        #expect(file.isFolder)
    }

    /// A Caracal older than this Serval sends no count, which has to read as
    /// "nothing was dropped" rather than failing the decode over a number.
    @Test func anOlderHostThatSendsNoCountReadsAsNothingDropped() throws {
        let wire = Data(#"""
        {"id":"i-2","origin":"host","sequence":1,"kind":"file","byteCount":128,
         "crateId":"s-2","name":"Project",
         "entries":[{"path":"Project","directory":true}]}
        """#.utf8)
        let item = try JSONDecoder().decode(ClipboardItem.self, from: wire)
        let file = try #require(item.file)
        #expect(file.skippedCount == 0)
    }
}

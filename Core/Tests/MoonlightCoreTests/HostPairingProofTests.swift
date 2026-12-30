import Foundation
import Testing
@testable import MoonlightCore

/// What counts as proof that a host has stopped recognizing this Mac.
///
/// The case behind these: a PC is paired, then Caracal is
/// reinstalled on it. The new install has a new certificate and a new uuid and
/// has never heard of this client, but the record on this side still says
/// paired, so Serval kept sending authenticated requests with a certificate the
/// new host did not trust. The host could not be paired again because nothing
/// offered to.
@Suite struct HostPairingProofTests {

    @Test func aReinstalledHostIsProofEvenOnTheUnpinnedProbe() {
        let record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        let answer = Self.serverInfo(uuid: "9c1d4e77-6a02-4f18-b0d3-77e1c2a45f90", pairStatus: 0)
        #expect(record.revocation(from: answer, authenticated: false)
                == .hostIdentityChanged(was: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31",
                                        now: "9c1d4e77-6a02-4f18-b0d3-77e1c2a45f90"))
    }

    /// The router gave an offline PC's address to another PC running Caracal.
    /// Its answer is about itself. Reading it as a reinstall threw away the
    /// pairing of a PC that was only asleep.
    @Test func anotherPCAtTheSameAddressIsNotProof() {
        let record = Self.paired(uuid: "uuid-1")
        var answer = Self.serverInfo(uuid: "uuid-2", pairStatus: 0)
        answer.hostname = "OTHER-PC"
        #expect(record.source(of: answer, authenticated: false) == .otherMachine)
        #expect(record.revocation(from: answer, authenticated: false) == nil)
    }

    /// Two PCs can share a name. One that is known to be on the network, or on
    /// the list, under that uuid is not this one reinstalled.
    @Test func aPCKnownElsewhereIsNotThisOneReinstalled() {
        let record = Self.paired(uuid: "uuid-1")
        let answer = Self.serverInfo(uuid: "uuid-2", pairStatus: 0)
        #expect(record.source(of: answer, authenticated: false) == .reinstalled)
        #expect(record.source(of: answer, authenticated: false, isKnownElsewhere: true)
                == .otherMachine)
    }

    /// A host with a name of its own on the list is still recognized by what
    /// the PC called itself last time.
    @Test func aReinstalledHostIsRecognizedByTheNameItReported() {
        var record = Self.paired(uuid: "uuid-1")
        record.name = "Basement"
        record.reportedName = "gaming-pc"
        #expect(record.source(of: Self.serverInfo(uuid: "uuid-2", pairStatus: 0),
                              authenticated: false) == .reinstalled)
    }

    /// The pinned certificate settles it, whatever the names say.
    @Test func anAnswerOverThePinnedCertificateIsAlwaysTheSamePC() {
        let record = Self.paired(uuid: "uuid-1")
        var answer = Self.serverInfo(uuid: "uuid-2", pairStatus: 1)
        answer.hostname = "RENAMED-PC"
        #expect(record.source(of: answer, authenticated: true) == .reinstalled)
    }

    /// The reinstall that keeps the host's certificate but clears its paired
    /// clients: TLS still succeeds, and the answer itself says no.
    @Test func aTLSAnswerSayingPairStatusZeroIsProof() {
        let record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        let answer = Self.serverInfo(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31", pairStatus: 0)
        #expect(record.revocation(from: answer, authenticated: true) == .hostReportsUnpaired)
    }

    /// The unpinned fallback has no client certificate to judge, so PairStatus
    /// there is 0 for everyone. Reading it as proof would unpair healthy hosts.
    @Test func pairStatusZeroWithoutClientAuthenticationIsNotProof() {
        let record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        let answer = Self.serverInfo(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31", pairStatus: 0)
        #expect(record.revocation(from: answer, authenticated: false) == nil)
    }

    @Test func aHostThatStillKnowsThisMacIsNotProof() {
        let record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        let answer = Self.serverInfo(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31", pairStatus: 1)
        #expect(record.revocation(from: answer, authenticated: true) == nil)
    }

    /// Older GFE omits PairStatus and omits uniqueid, and `ServerInfo` decodes
    /// both as absent. Absent is not a denial.
    @Test func anAnswerWithNoIdentityAtAllIsNotProof() {
        let record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        var answer = Self.serverInfo(uuid: "", pairStatus: 0)
        #expect(record.revocation(from: answer, authenticated: false) == nil)
        answer.uniqueID = nil
        #expect(record.revocation(from: answer, authenticated: false) == nil)
    }

    /// A record with no uuid yet has nothing to compare against, and a record
    /// that was never paired has no pairing to lose.
    @Test func onlyAPairedRecordHoldingAUUIDCanBeRevoked() {
        var record = Self.paired(uuid: nil)
        let answer = Self.serverInfo(uuid: "9c1d4e77-6a02-4f18-b0d3-77e1c2a45f90", pairStatus: 0)
        #expect(record.revocation(from: answer, authenticated: false) == nil)

        record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        record.pairState = .unpaired
        #expect(record.revocation(from: answer, authenticated: true) == nil)
    }

    /// The other half of a reinstall: the record has to adopt the identity the
    /// machine now answers with, or it goes on describing a host that no longer
    /// exists and cannot claim its own advertisements back.
    @Test func absorbAdoptsTheUUIDTheHostNowReports() {
        var record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        let changed = record.absorb(serverInfo: Self.serverInfo(
            uuid: "9c1d4e77-6a02-4f18-b0d3-77e1c2a45f90", pairStatus: 0),
                                    respondingAddress: "192.168.1.43")
        #expect(changed)
        #expect(record.hostUUID == "9c1d4e77-6a02-4f18-b0d3-77e1c2a45f90")
    }

    /// An answer that carries no uuid leaves the one on record alone.
    @Test func absorbKeepsAKnownUUIDWhenTheAnswerHasNone() {
        var record = Self.paired(uuid: "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        var answer = Self.serverInfo(uuid: "", pairStatus: 1)
        answer.uniqueID = nil
        record.absorb(serverInfo: answer, respondingAddress: "192.168.1.43")
        #expect(record.hostUUID == "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
    }

    // MARK: - Helpers

    static func paired(uuid: String?) -> HostRecord {
        HostRecord(name: "GAMING-PC", hostUUID: uuid,
                   addresses: HostAddresses(local: "192.168.1.43"),
                   pairState: .paired, pinnedServerCertDER: Data([0xFF]))
    }

    static func serverInfo(uuid: String, pairStatus: Int) -> ServerInfo {
        ServerInfo(state: "SUNSHINE_SERVER_FREE", appVersion: "7.1.431.0", gfeVersion: nil,
                   pairStatus: pairStatus, serverCodecModeSupport: 259,
                   uniqueID: uuid, hostname: "GAMING-PC")
    }
}

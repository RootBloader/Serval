import Foundation
import Testing
import X509
@testable import MoonlightCore

/// Pairing responses recorded from a real Sunshine host, byte for byte as they
/// came off the wire.
///
/// The synthetic host in `PairingTests` proves the handshake is
/// self-consistent. These prove it against what Sunshine actually sends:
/// uppercase hex, a `paired` element whose position moves between steps, and
/// the exact field widths the code slices blind. Nothing here is secret. The
/// certificate is a self-signed public certificate with the fixed subject
/// every Sunshine install uses, and the challenge material belongs to a
/// pairing that was replaced before this was committed.
@Suite struct SunshineTranscriptTests {

    /// Step 1, `getServerCert`, as Sunshine sent it.
    static let getServerCert = #"""
<?xml version="1.0" encoding="utf-8"?>
<root status_code="200"><paired>1</paired><plaincert>2D2D2D2D2D424547494E2043455254494649434154452D2D2D2D2D0A4D494943306A434341627167417749424167495542564F6238324858617737386E574C345273424D43556758555649774451594A4B6F5A496876634E4151454C0A42514177497A45684D42384741315545417777595533567563326870626D5567523246745A584E30636D56686253424962334E304D423458445449324D4459780A4D7A41784D5449774E466F58445451324D4459774F4441784D5449774E466F77497A45684D42384741315545417777595533567563326870626D5567523246740A5A584E30636D56686253424962334E304D494942496A414E42676B71686B6947397730424151454641414F43415138414D49494243674B43415145417875354C0A5A356A72657A65434C633743434C3739373462624356663558367A342B434E62583774497457576448356D564573527567676C5838424777304B664E72346A370A456B33787A676E3876472B64504F455A56505056705368664831756F726248677A797A65496B3870526B64365A386B337A5A42306B565770366F5065704A71620A5A626B7A577256654B775A7233537847512B597474576E4F62386C57782F63576C43306D62622F5261464F50756E5A4D387438417530796F32744933763734370A6C5750514C754E4D466B72617A6B6646794A6E4C5148644A4B44624B576C36624F47624D53472F4D334B71506E64687A7A392B34506B63744D547047335730310A55416C2B6E5048727A616A674D65714F394C6F5855302B4A496A6D4E427545334C67662B656765726349744B6458706E394A592B35427861756968786B4D65650A64513730396948494850763941686A316D774944415141424D4130474353714753496233445145424377554141344942415141734D4842724D3857356841706E0A384249443061697A30316A65497330496B6C4631615454316849724E5947416F5442346B37515533324F38705A4E7A79336943654B552F7575766D505531464B0A6A4A44466474595A736B384B6B724B52645250735952706652556C31646666456234776F63594F4462767976532F677036613133424A523835425A48394D55770A36796667766251516358333277516F4C73377064745A51775A61416B5533306878625A367631344E65766D746F3048466A772B7A755333667A6D65735757564E0A6E4C592B6F747A5332414C31744E53595441765775396D6147725338626C3679484C6A5A35524E686C516E3133386556546E4371786A346F706A41416C616F4F0A6552396F746143673439514F43396E7449537342636D57596C333961386E527451374C46664F6D44364B49592B5261706C74666D694476507437536A625435380A68704E6C4B54644C0A2D2D2D2D2D454E442043455254494649434154452D2D2D2D2D0A</plaincert></root>
"""#

    /// Step 2, `clientChallenge`, as Sunshine sent it.
    static let clientChallenge = #"""
<?xml version="1.0" encoding="utf-8"?>
<root status_code="200"><paired>1</paired><challengeresponse>9D35DBFAD4F89C25D17E6220F353EF0405796F4CCBFFA659382BBB46719AAD06C50B60AF69B7586AA2123CA31BB951E3</challengeresponse></root>
"""#

    /// Step 3, `serverChallengeResponse`, as Sunshine sent it.
    static let serverChallengeResponse = #"""
<?xml version="1.0" encoding="utf-8"?>
<root status_code="200"><pairingsecret>17FD4FC76DFF3C33188626B9383D01D55DB78C01F0C37FD6EFC37AEFC9EA62DD7F232332A76B747FD8D3FF26981B657A997F47CAA6BBB5034BF3077A852EC6A0BC9643D42BEF3AB76EDBA87FD5F1534E26687661139442539CF09548F07E6896BD64443395107501AA797A3FF9A4BADCA7B47BCC7B760DFB77EE7F50BB5477D9E5378C218C6EEA45AFC431DD0B737518EC99CA2AA95E27A9742CFECC6F7039CE43CB0370B6D81482D4AD3BD344CCC0359DAA9E4CCC2D5B322520E3D7AE301B0142E6DF1F8926BB50078BE00B8411BCD62E943E264730931C707DD679624BB9E8EF8D2AFFFF94C5364BB2A3325E87780DA6534ABCF7CE7533EE5C097321EAAB44211FBA1FFB13F95DE6B12E3B98B520A6</pairingsecret><paired>1</paired></root>
"""#

    /// Step 4, `clientPairingSecret`, as Sunshine sent it.
    static let clientPairingSecret = #"""
<?xml version="1.0" encoding="utf-8"?>
<root status_code="200"><paired>1</paired></root>
"""#

    /// Step 5, `pairChallenge`, as Sunshine sent it.
    static let pairChallenge = #"""
<?xml version="1.0" encoding="utf-8"?>
<root status_code="200"><paired>1</paired></root>
"""#

    // MARK: - Response shapes

    @Test(arguments: [
        (SunshineTranscriptTests.getServerCert, "plaincert"),
        (SunshineTranscriptTests.clientChallenge, "challengeresponse"),
        (SunshineTranscriptTests.serverChallengeResponse, "pairingsecret"),
        (SunshineTranscriptTests.clientPairingSecret, nil),
        (SunshineTranscriptTests.pairChallenge, nil)
    ])
    func everyRecordedStepDecodesAsPairedAndSuccessful(_ body: String, payload: String?) throws {
        let response = try NvPairResponse.decode(Data(body.utf8))
        #expect(response.statusCode == 200)
        #expect(response.fields["paired"] == "1")
        if let payload {
            let hex = try #require(response.fields[payload])
            #expect(PairingCrypto.hexDecode(hex) != nil)
        }
    }

    /// Sunshine sends hex in uppercase. A decoder that only took lowercase
    /// would fail on every step that carries a payload.
    @Test func sunshineSendsUppercaseHex() throws {
        let response = try NvPairResponse.decode(Data(Self.clientChallenge.utf8))
        let hex = try #require(response.fields["challengeresponse"])
        #expect(hex == hex.uppercased())
        #expect(hex != hex.lowercased())
        #expect(PairingCrypto.hexDecode(hex) != nil)
    }

    /// Step 3 puts `pairingsecret` before `paired`; every other step puts
    /// `paired` first. Parsing has to be order-independent.
    @Test func elementOrderVariesBetweenSteps() throws {
        let third = Self.serverChallengeResponse
        let secretAt = try #require(third.range(of: "<pairingsecret>"))
        let pairedAt = try #require(third.range(of: "<paired>"))
        #expect(secretAt.lowerBound < pairedAt.lowerBound)

        let response = try NvPairResponse.decode(Data(third.utf8))
        #expect(response.fields["paired"] == "1")
        #expect(response.fields["pairingsecret"] != nil)
    }

    // MARK: - Field widths the handshake slices blind

    /// 48 bytes: a 32-byte SHA-256 digest then the host's 16-byte challenge.
    /// The code reads those offsets without being told the length.
    @Test func challengeResponseIsThreeAESBlocks() throws {
        let response = try NvPairResponse.decode(Data(Self.clientChallenge.utf8))
        let hex = try #require(response.fields["challengeresponse"])
        let blob = try #require(PairingCrypto.hexDecode(hex))
        #expect(blob.count == 48)
        #expect(blob.count % PairingCrypto.blockSize == 0)
        #expect(blob.count >= PairingHashAlgorithm.sha256.digestLength + PairingCrypto.nonceLength)
    }

    /// 272 bytes: a 16-byte secret then a 256-byte RSA-2048 signature. The
    /// implementation takes the remainder after 16 rather than a fixed 256;
    /// this is the measurement that says the two agree on real hardware.
    @Test func pairingSecretIsSixteenBytesThenAnRSA2048Signature() throws {
        let response = try NvPairResponse.decode(Data(Self.serverChallengeResponse.utf8))
        let hex = try #require(response.fields["pairingsecret"])
        let blob = try #require(PairingCrypto.hexDecode(hex))
        #expect(blob.count == 272)
        #expect(blob.dropFirst(PairingCrypto.nonceLength).count == 256)
    }

    // MARK: - The host certificate

    @Test func hostCertificateParsesAndPinsToTheBytesInThePEM() throws {
        let response = try NvPairResponse.decode(Data(Self.getServerCert.utf8))
        let hex = try #require(response.fields["plaincert"])
        let (der, certificate) = try PairingSession.decodeServerCertificate(pem: hex)

        #expect(!der.isEmpty)
        #expect("\(certificate.subject)".contains("Sunshine Gamestream Host"))
        #expect(certificate.subject == certificate.issuer)

        // What gets pinned has to be the exact bytes, so a re-encode must not
        // be involved: parse the DER again and compare.
        let reparsed = try Certificate(derEncoded: Array(der))
        #expect(reparsed == certificate)
    }

    /// Sunshine's certificate is valid for twenty years from issue, so a
    /// client that pins it does not have to plan for rotation inside M1.
    @Test func hostCertificateIsLongLived() throws {
        let response = try NvPairResponse.decode(Data(Self.getServerCert.utf8))
        let hex = try #require(response.fields["plaincert"])
        let (_, certificate) = try PairingSession.decodeServerCertificate(pem: hex)
        let span = certificate.notValidAfter.timeIntervalSince(certificate.notValidBefore)
        #expect(span > 19 * 365 * 24 * 60 * 60)
    }
}

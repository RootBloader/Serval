import Foundation
import Testing
@testable import MoonlightCore

@Suite struct NvHTTPTests {

    // MARK: - Fixtures

    /// GFE 3.x serverinfo: pretty-printed, nested SupportedDisplayMode.
    static let gfeServerInfo = """
        <?xml version="1.0" encoding="utf-8"?>
        <root protocol_version="0.1" query_port="47989" status_code="200">
          <hostname>HOSTPC</hostname>
          <appversion>7.1.431.0</appversion>
          <GfeVersion>3.20.4.14</GfeVersion>
          <uniqueid>7AC53905-DAF5-72A4-0070-E644C9563B21</uniqueid>
          <HttpsPort>47984</HttpsPort>
          <ExternalPort>47989</ExternalPort>
          <mac>a8:5e:45:00:11:22</mac>
          <MaxLumaPixelsHEVC>1869449984</MaxLumaPixelsHEVC>
          <LocalIP>192.168.1.50</LocalIP>
          <ServerCodecModeSupport>259</ServerCodecModeSupport>
          <SupportedDisplayMode>
            <DisplayMode>
              <Width>1920</Width>
              <Height>1080</Height>
              <RefreshRate>60</RefreshRate>
            </DisplayMode>
          </SupportedDisplayMode>
          <PairStatus>1</PairStatus>
          <SessionActive>0</SessionActive>
          <state>MJOLNIR_STATE_SERVER_AVAILABLE</state>
        </root>
        """

    /// Sunshine serverinfo: single line, self-closing empty element, busy state.
    static let sunshineServerInfo = #"<?xml version="1.0" encoding="utf-8"?><root status_code="200"><hostname>sunshine-host</hostname><appversion>7.1.431.0</appversion><GfeVersion>3.23.0.74</GfeVersion><uniqueid>0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31</uniqueid><HttpsPort>47984</HttpsPort><ExternalPort>47989</ExternalPort><MaxLumaPixelsHEVC>1869449984</MaxLumaPixelsHEVC><mac>00:00:00:00:00:00</mac><LocalIP>10.0.0.2</LocalIP><ServerCodecModeSupport>65793</ServerCodecModeSupport><SupportedDisplayMode/><PairStatus>1</PairStatus><SessionActive>1</SessionActive><state>SUNSHINE_SERVER_BUSY</state></root>"#

    private static func data(_ fixture: String) -> Data {
        Data(fixture.utf8)
    }

    // MARK: - serverinfo

    @Test func gfeServerInfoDecodes() throws {
        let info = try ServerInfo.decode(Self.data(Self.gfeServerInfo))
        #expect(info.state == "MJOLNIR_STATE_SERVER_AVAILABLE")
        #expect(info.appVersion == "7.1.431.0")
        #expect(info.gfeVersion == "3.20.4.14")
        #expect(info.pairStatus == 1)
        #expect(!info.sessionActive)
        #expect(info.serverCodecModeSupport == 259)
        // The host's own identity, which the add-by-address flow refuses
        // duplicates on.
        #expect(info.uniqueID == "7AC53905-DAF5-72A4-0070-E644C9563B21")
        // The wake-on-LAN target rides serverinfo; GFE reports a real one.
        #expect(info.mac == "a8:5e:45:00:11:22")
        // The host's own name, which a by-IP record adopts in place of its address.
        #expect(info.hostname == "HOSTPC")
    }

    @Test func sunshineServerInfoDecodes() throws {
        let info = try ServerInfo.decode(Self.data(Self.sunshineServerInfo))
        #expect(info.state == "SUNSHINE_SERVER_BUSY")
        #expect(info.appVersion == "7.1.431.0")
        #expect(info.gfeVersion == "3.23.0.74")
        #expect(info.pairStatus == 1)
        #expect(info.sessionActive)
        #expect(info.serverCodecModeSupport == 65793)
        #expect(info.uniqueID == "0f2f0ac2-2b18-4b3d-a5c9-1f8e2f9a6b31")
        // Sunshine can report an all-zero MAC; decode keeps it verbatim and
        // WakeOnLAN.reportedMAC is what rejects it.
        #expect(info.mac == "00:00:00:00:00:00")
        #expect(info.hostname == "sunshine-host")
    }

    /// Captured from a Vibeshine 1.16.0-stable.3 host, unpaired, over HTTP,
    /// with the name and unique ID replaced.
    ///
    /// Here because the two fixtures above were written by hand to agree with
    /// the parser rather than with a host, so they cannot catch a wrong key:
    /// reading `Hostname` for `hostname` passes them while every by-IP record
    /// keeps its address as its label. A fixture nobody typed cannot make that
    /// mistake.
    ///
    /// Note what is *not* in it. There is no `ExternalIP`: Sunshine emits that
    /// only when `external_ip` is set in `sunshine.conf`, so an empty `remote`
    /// slot on a Sunshine host is the protocol behaving, not a bug. And
    /// `LocalIP` is `127.0.0.1` because the request came from the PC itself,
    /// which is the same loopback answer `absorb(serverInfo:)` refuses to file.
    static let vibeshineServerInfo = #"<?xml version="1.0" encoding="utf-8"?>"# + "\n" + #"<root status_code="200"><hostname>GAMING-PC</hostname><appversion>7.1.431.-1</appversion><GfeVersion>3.23.0.74</GfeVersion><uniqueid>01234567-89AB-CDEF-0123-456789ABCDEF</uniqueid><HttpsPort>47984</HttpsPort><ExternalPort>47989</ExternalPort><mac>00:00:00:00:00:00</mac><LocalIP>127.0.0.1</LocalIP><MaxLumaPixelsHEVC>1869449984</MaxLumaPixelsHEVC><ServerCodecModeSupport>2032385</ServerCodecModeSupport><PairStatus>0</PairStatus><SessionActive>0</SessionActive><state>SUNSHINE_SERVER_FREE</state></root>"#

    @Test func vibeshineServerInfoReportsItsHostname() throws {
        let info = try ServerInfo.decode(Self.data(Self.vibeshineServerInfo))
        #expect(info.hostname == "GAMING-PC")
        #expect(info.uniqueID == "01234567-89AB-CDEF-0123-456789ABCDEF")
        #expect(info.state == "SUNSHINE_SERVER_FREE")
        #expect(info.pairStatus == 0)
        #expect(info.localIP == "127.0.0.1")
        #expect(info.externalIP == nil)
    }

    /// The whole point of parsing the name: a record labelled by the address
    /// the user typed takes the host's own name on the first probe.
    @Test func byIPRecordAdoptsTheReportedHostname() throws {
        let info = try ServerInfo.decode(Self.data(Self.vibeshineServerInfo))
        var record = HostRecord(name: "192.168.1.42",
                                addresses: HostAddresses(local: "192.168.1.42",
                                                         manual: "192.168.1.42"),
                                port: 47989,
                                manuallyAdded: true)
        record.absorb(serverInfo: info, respondingAddress: "192.168.1.42")
        #expect(record.name == "GAMING-PC")
        // The loopback LocalIP must not become the host's LAN address.
        #expect(record.addresses.local == "192.168.1.42")
    }

    // MARK: - pair

    @Test func pairResponseKeepsHexFieldsAndStatus() throws {
        let xml = #"<root status_code="200"><paired>1</paired><plaincert>3082041A30820202A003</plaincert></root>"#
        let response = try NvPairResponse.decode(Self.data(xml))
        #expect(response.statusCode == 200)
        #expect(response.statusMessage == nil)
        #expect(response.fields["paired"] == "1")
        #expect(response.fields["plaincert"] == "3082041A30820202A003")
    }

    @Test func pairFailureReturnsInsteadOfThrowing() throws {
        let xml = #"<root status_code="400" status_message="Invalid challenge"><paired>0</paired></root>"#
        let response = try NvPairResponse.decode(Self.data(xml))
        #expect(response.statusCode == 400)
        #expect(response.statusMessage == "Invalid challenge")
        #expect(response.fields["paired"] == "0")
    }

    // MARK: - Error mapping

    @Test func status401MapsToUnpaired() {
        let xml = #"<root status_code="401" status_message="Invalid uniqueid"><appversion>7.1.431.0</appversion></root>"#
        do {
            _ = try ServerInfo.decode(Self.data(xml))
            Issue.record("decode succeeded on a 401 body")
        } catch NvHTTPError.unpaired {
            // expected
        } catch {
            Issue.record("expected unpaired, got \(error)")
        }
    }

    @Test func nonSuccessStatusMapsToServerError() {
        let xml = #"<root status_code="5031" status_message="All sessions must be disconnected before quitting"/>"#
        do {
            _ = try ServerInfo.decode(Self.data(xml))
            Issue.record("decode succeeded on an error body")
        } catch NvHTTPError.serverError(let code, let message) {
            #expect(code == 5031)
            #expect(message == "All sessions must be disconnected before quitting")
        } catch {
            Issue.record("expected serverError, got \(error)")
        }
    }

    @Test func truncatedBodyMapsToMalformedResponse() {
        let truncated = String(Self.gfeServerInfo.prefix(140))
        do {
            _ = try ServerInfo.decode(Self.data(truncated))
            Issue.record("decode succeeded on a truncated body")
        } catch NvHTTPError.malformedResponse {
            // expected
        } catch {
            Issue.record("expected malformedResponse, got \(error)")
        }
    }

    @Test func nonXMLBodyMapsToMalformedResponse() {
        do {
            _ = try ServerInfo.decode(Self.data(#"{"error": "not xml"}"#))
            Issue.record("decode succeeded on a JSON body")
        } catch NvHTTPError.malformedResponse {
            // expected
        } catch {
            Issue.record("expected malformedResponse, got \(error)")
        }
    }

    @Test func xmlWithoutStatusCodeMapsToMalformedResponse() {
        // Well-formed XML that is not a GameStream reply, e.g. a proxy's
        // HTML error page.
        do {
            _ = try ServerInfo.decode(Self.data("<html><body>404 Not Found</body></html>"))
            Issue.record("decode succeeded on an HTML body")
        } catch NvHTTPError.malformedResponse {
            // expected
        } catch {
            Issue.record("expected malformedResponse, got \(error)")
        }
    }

    @Test func connectionRefusedMapsToUnreachable() async {
        // Port 1 on loopback has no listener; connect fails immediately.
        let client = NvHTTPClient(address: HostAddress(host: "127.0.0.1", httpPort: 1),
                                  credentials: nil, pinnedServerCertDER: nil)
        do {
            _ = try await client.serverInfo()
            Issue.record("serverInfo succeeded against a closed port")
        } catch NvHTTPError.unreachable {
            // expected
        } catch {
            Issue.record("expected unreachable, got \(error)")
        }
    }

    // MARK: - HostAddress

    @Test func hostAddressUsesOneTLSAPIPort() {
        let address = HostAddress(host: "gamestream.local")
        #expect(address.httpPort == 9411)
        #expect(address.httpsPort == 9411)
        #expect(HostAddress(host: "10.0.0.2", httpPort: 51989).httpsPort == 51989)
    }
}

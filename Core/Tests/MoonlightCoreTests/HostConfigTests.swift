import Foundation
import Synchronization
import Testing
@testable import MoonlightCore

/// The Host setup tab's contract with the Caracal `/config` endpoint, pinned
/// against a fixture generated from the host's real `config_schema.cpp` table:
/// 90 schema entries, one value from a test config file, and the real version
/// token for those bytes.
@Suite struct HostConfigTests {

    // MARK: - The wire document

    @Test func fixtureDecodesWhole() throws {
        let document = try Self.fixture()

        #expect(document.schemaVersion == 1)
        #expect(document.configVersion
                == "e2cdbb77e23e080d815cd8ac64f08b73f58439aa94b7e5b351d0d2dd7dec208f")
        #expect(document.keys.count == 90)
        #expect(document.values == [
            "address_family": "both"
        ])
        #expect(document.enums.displays == [
            HostConfigDisplay(id: "{53a1500a-f8a6-58c1-b890-1529d65d74c4}",
                              friendlyName: "Generic PnP Monitor",
                              outputName: #"\\.\DISPLAY1"#)
        ])
        #expect(document.enums.gamepads == ["auto", "x360", "ds4"])
    }

    @Test func schemaShapesSurviveDecoding() throws {
        let document = try Self.fixture()

        // Closed, half-open, and absent ranges.
        let packetSize = try #require(document.key(named: "packetsize"))
        #expect(packetSize.lowerBound == 0 && packetSize.upperBound == 65535)
        #expect(packetSize.inRange(0) && packetSize.inRange(65535))
        #expect(!packetSize.inRange(-1) && !packetSize.inRange(65536))
        let threads = try #require(document.key(named: "min_threads"))
        #expect(threads.lowerBound == 1 && threads.upperBound == nil)
        #expect(threads.inRange(512))
        #expect(document.key(named: "capture")?.lowerBound == nil)

        // Heterogeneous defaults keep their JSON types.
        #expect(document.key(named: "qp")?.defaultValue == .int(28))
        #expect(document.key(named: "key_repeat_frequency")?.defaultValue == .double(24.9))
        #expect(document.key(named: "keybindings")?.defaultValue
                == .array([.int(16), .int(160), .int(17), .int(162), .int(18), .int(164)]))
        #expect(document.key(named: "dd_mode_remapping")?.defaultValue
                == .object(["mixed": .array([]), "resolution_only": .array([]),
                            "refresh_rate_only": .array([])]))

        // Control kinds derive from the wire type.
        #expect(document.key(named: "mouse")?.type == .bool)
        #expect(document.key(named: "sw_preset")?.type == .choice)
        #expect(document.key(named: "output_name")?.type == .dynamicChoice)
        #expect(document.key(named: "output_name")?.enumSource == "displays")
        #expect(document.key(named: "keybindings")?.type == .intMap)
        #expect(document.key(named: "csrf_allowed_origins")?.type == .stringList)
        #expect(document.key(named: "pkey")?.type == .path)
    }

    /// A schema this client predates must decode, not fail: new types and
    /// effects render read-only with their raw names rather than refusing the
    /// whole document.
    @Test func unknownTypesAndEffectsDecodeAsUnknown() throws {
        let document = try HostConfigDocument.decode(Data("""
            {"schema_version": 1, "config_version": "ab", "values": {},
             "enums": {"displays": [], "gamepads": []},
             "keys": [{"name": "future", "type": "color", "group": "capture",
                       "effect": "next-boot"}]}
            """.utf8))

        let key = try #require(document.key(named: "future"))
        #expect(key.type == .unknown("color"))
        #expect(key.effect == .unknown("next-boot"))
        #expect(key.effect.badge == "next-boot")
        #expect(!HostConfigPresentation.isEditable(key))
    }

    // MARK: - Values, defaults, and the honest Automatic

    @Test func fileValueWinsOverDefault() throws {
        let document = try Self.fixture()
        let family = try #require(document.key(named: "address_family"))
        #expect(HostConfigPresentation.displayValue(for: family, in: document) == "both")
    }

    @Test func absentValueShowsTheSchemaDefault() throws {
        let document = try Self.fixture()
        let qp = try #require(document.key(named: "qp"))
        #expect(HostConfigPresentation.displayValue(for: qp, in: document) == "28")
        let repeatRate = try #require(document.key(named: "key_repeat_frequency"))
        #expect(HostConfigPresentation.displayValue(for: repeatRate, in: document) == "24.9")
    }

    /// Ten keys carry no compile-time default; the row says Automatic
    /// rather than fabricating a value the host never reported.
    @Test func runtimeDefaultKeysShowAutomatic() throws {
        let document = try Self.fixture()
        let runtimeKeys = ["encoder", "gamepad", "sunshine_name", "vt_coder",
                           "vaapi_quality", "vaapi_rc", "pkey", "cert",
                           "log_path", "credentials_file"]

        #expect(document.keys.filter { $0.defaultValue == nil }.map(\.name).sorted()
                == runtimeKeys.sorted())
        for name in runtimeKeys {
            let key = try #require(document.key(named: name))
            #expect(HostConfigPresentation.displayValue(for: key, in: document) == "Automatic")
        }
    }

    // MARK: - Sections

    /// The fixture serves groups in table order (encoder first); the tab
    /// renders them in the fixed presentation order (capture first).
    @Test func sectionsFollowTheFixedOrderNotServeOrder() throws {
        let document = try Self.fixture()
        let sections = HostConfigPresentation.sections(for: document)

        #expect(sections.map(\.id) == [
            "capture", "display_device", "video", "encoder", "encoder_nvenc",
            "encoder_qsv", "encoder_amd", "audio", "input", "stream", "server"
        ])
        #expect(sections.first?.title == "Capture")
        #expect(sections.last?.title == "Server")
        // Every visible key lands in exactly one section.
        let placed = sections.flatMap(\.keys).map(\.name)
        #expect(placed.count == Set(placed).count)
        // 90 fixture entries, minus the two webui-group keys and the nine
        // Vulkan, VA-API and VideoToolbox
        // keys this fixture still carries from a host that served all four
        // retired groups.
        #expect(placed.count == 79)
    }

    /// This fixture predates the host dropping its browser settings page and
    /// its three non-Windows encoder sections, so it still serves all four
    /// groups. An unknown group is normally rendered under its own id so a
    /// newer host can surface settings this client has not heard of; a retired
    /// one must not be, or removing the section would only have cost it its
    /// title.
    @Test func retiredGroupsAreNotRenderedEvenWhenServed() throws {
        let document = try Self.fixture()
        let retired = ["webui", "encoder_vk", "encoder_vaapi", "encoder_vt"]
        for group in retired {
            #expect(document.keys.contains { $0.group == group })
        }

        let sections = HostConfigPresentation.sections(for: document)
        #expect(!sections.contains { retired.contains($0.id) })
        #expect(!sections.flatMap(\.keys).contains { retired.contains($0.group) })
    }

    /// A group this client does not know appends at the end in serve order,
    /// so a new host group appears without a client release.
    @Test func unknownGroupAppendsInServeOrder() throws {
        var document = try Self.fixture()
        document.keys.append(HostConfigKey(name: "hdr_gain", type: .int,
                                           group: "rtx_hdr", effect: .nextStream))
        let sections = HostConfigPresentation.sections(for: document)

        #expect(sections.last?.id == "rtx_hdr")
        #expect(sections.last?.title == "rtx_hdr")
        #expect(sections.last?.keys.map(\.name) == ["hdr_gain"])
    }

    /// Rows come from the schema only. A file entry with no schema row is
    /// never rendered; the host preserves it through every write untouched.
    @Test func valueWithoutASchemaRowNeverRenders() throws {
        var document = try Self.fixture()
        document.values["vibeshine_file_state"] = "vibeshine_state.json"
        let rendered = HostConfigPresentation.sections(for: document).flatMap(\.keys).map(\.name)

        #expect(!rendered.contains("vibeshine_file_state"))
    }

    /// `global_prep_cmd` is the one command-executing key. It renders, read
    /// only, rather than hiding what the host runs at stream start.
    @Test func globalPrepCmdIsVisibleAndRefused() throws {
        let document = try Self.fixture()
        let prep = try #require(document.key(named: "global_prep_cmd"))

        #expect(document.keys.filter(\.executesCommand).map(\.name) == ["global_prep_cmd"])
        #expect(!prep.writable)
        #expect(prep.isReadOnly)
        #expect(!HostConfigPresentation.isEditable(prep))
        #expect(HostConfigPresentation.isVisible(prep, in: document))
    }

    // MARK: - Effects

    @Test func effectClassesMatchTheSchema() throws {
        let document = try Self.fixture()
        let live = document.keys.filter { $0.effect == .live }.map(\.name).sorted()
        #expect(live == ["controller", "keyboard", "mouse", "notify_pre_releases"])
        #expect(document.keys.filter { $0.effect == .restart }.count == 13)
        #expect(document.keys.filter { $0.effect == .nextStream }.count == 73)
    }

    @Test func effectBadgesNameWhenAChangeLands() {
        #expect(HostConfigEffect.live.badge == nil)
        #expect(HostConfigEffect.nextStream.badge == "next stream")
        #expect(HostConfigEffect.restart.badge == "after restart")
    }

    // MARK: - Hazards

    @Test func exactlySevenKeysCarryLockout() throws {
        let document = try Self.fixture()
        #expect(document.keys.filter(\.lockout).map(\.name).sorted() == [
            "address_family", "cert", "credentials_file", "external_ip",
            "lan_encryption_mode", "pkey", "wan_encryption_mode"
        ])
    }

    @Test func hazardClassesMatchTheDesign() throws {
        let document = try Self.fixture()
        func hazard(_ name: String) throws -> HostConfigHazard? {
            HostConfigPresentation.hazard(for: try #require(document.key(named: name)))
        }

        #expect(try hazard("address_family") == .endpointMover)
        #expect(try hazard("external_ip") == .endpointMover)
        #expect(try hazard("pkey") == .identityPath)
        #expect(try hazard("cert") == .identityPath)
        #expect(try hazard("lan_encryption_mode") == .encryptionMode)
        #expect(try hazard("wan_encryption_mode") == .encryptionMode)
        #expect(try hazard("max_bitrate") == nil)

        // Retype-to-confirm for the keys that can lock the client out; the
        // encryption modes revert from their own row and get a plain confirm.
        #expect(HostConfigPresentation.requiresRetype(.endpointMover))
        #expect(HostConfigPresentation.requiresRetype(.identityPath))
        #expect(HostConfigPresentation.requiresRetype(.unknownLockout))
        #expect(!HostConfigPresentation.requiresRetype(.encryptionMode))
    }

    /// A lockout key this client does not know by name still gets the
    /// strongest guard rather than a guess at a softer one.
    @Test func unknownLockoutKeyGetsRetype() {
        let key = HostConfigKey(name: "future_secret", type: .string, group: "server",
                                effect: .restart, lockout: true)
        #expect(HostConfigPresentation.hazard(for: key) == .unknownLockout)
    }

    // MARK: - The simple set

    /// Headless maps to `virtual_display_mode`, which this schema does not
    /// serve yet, so the simple set renders three rows and fakes nothing.
    @Test func simpleSetSkipsKeysTheSchemaDoesNotServe() throws {
        let document = try Self.fixture()
        let served = HostConfigPresentation.simpleKeys.compactMap { document.key(named: $0) }

        #expect(served.map(\.name) == ["output_name", "sunshine_name", "upnp"])

        // The advanced area excludes what the simple set already shows.
        let advanced = HostConfigPresentation
            .sections(for: document, excluding: Set(HostConfigPresentation.simpleKeys))
            .flatMap(\.keys).map(\.name)
        #expect(!advanced.contains("output_name"))
        #expect(!advanced.contains("upnp"))
        #expect(!advanced.contains("port"))
        // The five rows that moved out of the simple set are in Advanced now,
        // not lost between the two.
        for moved in ["dd_hdr_option", "encoder", "max_bitrate", "stream_audio", "gamepad"] {
            #expect(advanced.contains(moved))
        }
    }

    // MARK: - The editor and the version token

    @Test func postBodyCarriesTheTokenAndDirtyKeysOnly() throws {
        var editor = HostConfigEditor(document: try Self.fixture())
        editor.set("max_bitrate", to: .int(150000))
        editor.reset("fec_percentage")

        let body = try JSONSerialization.jsonObject(with: editor.postBody()) as? [String: Any]
        let root = try #require(body)
        #expect(root["config_version"] as? String == editor.document.configVersion)
        let settings = try #require(root["settings"] as? [String: Any])
        #expect(settings.count == 2)
        #expect(settings["max_bitrate"] as? Int == 150000)
        // Reset-to-default writes JSON null, which removes the key host-side.
        #expect(settings["fec_percentage"] is NSNull)
    }

    @Test func reEditingAKeyKeepsTheOriginalBase() throws {
        var editor = HostConfigEditor(document: try Self.fixture())
        editor.set("sunshine_name", to: .string("Living Room"))
        editor.set("sunshine_name", to: .string("Office"))

        #expect(editor.edits["sunshine_name"]?.basedOn == nil)
        #expect(editor.pendingValue(for: "sunshine_name") == .string("Office"))
        #expect(editor.dirtyKeys == ["sunshine_name"])
    }

    @Test func adoptingAWrittenReplyCommitsValuesClearsDirtyAndMovesTheToken() throws {
        var editor = HostConfigEditor(document: try Self.fixture())
        editor.set("mouse", to: .bool(false))
        editor.reset("fec_percentage")
        editor.adopt(HostConfigWriteReply(configVersion: "feed", applied: ["mouse"]))

        #expect(!editor.isDirty)
        #expect(editor.document.configVersion == "feed")
        #expect(editor.document.values["mouse"] == "false")
        #expect(editor.document.values["fec_percentage"] == nil)
    }

    /// The 409 path: the dirty key someone else also wrote becomes a
    /// conflict holding both values; the dirty key they left alone keeps its
    /// pending edit and rides the fresh token. Nothing merges silently.
    @Test func rebaseAfterAStaleWriteConflictsOnlyTheMovedKeys() throws {
        let base = try Self.fixture()
        var editor = HostConfigEditor(document: base)
        editor.set("sunshine_name", to: .string("Living Room PC"))
        editor.set("mouse", to: .bool(false))

        var fresh = base
        fresh.configVersion = "0abc"
        fresh.values["sunshine_name"] = "Office PC"

        let conflicts = editor.rebase(onto: fresh)
        #expect(conflicts == [
            HostConfigConflict(key: "sunshine_name", pendingValue: .string("Living Room PC"),
                               basedOn: nil, hostValue: "Office PC")
        ])
        #expect(editor.pendingValue(for: "sunshine_name") == nil)
        #expect(editor.pendingValue(for: "mouse") == .bool(false))
        #expect(editor.document.configVersion == "0abc")
    }

    @Test func rebaseTreatsARemovedKeyAsAConflict() throws {
        let base = try Self.fixture()
        var editor = HostConfigEditor(document: base)
        editor.set("address_family", to: .string("ipv4"))

        var fresh = base
        fresh.configVersion = "0abd"
        fresh.values["address_family"] = nil // the other writer reset it

        let conflicts = editor.rebase(onto: fresh)
        #expect(conflicts.count == 1)
        #expect(conflicts.first?.hostValue == nil)
        #expect(conflicts.first?.basedOn == "both")
    }

    // MARK: - Write replies

    @Test func writeReplyDecodesItsBuckets() throws {
        let reply = try HostConfigWriteReply.decode(Data("""
            {"config_version": "11ff", "applied": ["mouse"],
             "pending_stream": ["qp"], "pending_restart": ["address_family", "upnp"]}
            """.utf8))

        #expect(reply.configVersion == "11ff")
        #expect(reply.applied == ["mouse"])
        #expect(reply.pendingStream == ["qp"])
        #expect(reply.pendingRestart == ["address_family", "upnp"])
    }

    @Test func writeReplyToleratesAbsentBuckets() throws {
        let reply = try HostConfigWriteReply.decode(Data(#"{"config_version": "11ff"}"#.utf8))
        #expect(reply.applied.isEmpty && reply.pendingStream.isEmpty
                && reply.pendingRestart.isEmpty)
    }

    @Test func rejectionsDecodeObjectsAndPlainStrings() {
        let rejections = HostConfigWriteRejection.decodeList(Data("""
            {"errors": [{"key": "packetsize", "message": "65536 is above 65535"},
                        "config file unreadable"]}
            """.utf8))

        #expect(rejections == [
            HostConfigWriteRejection(key: "packetsize", message: "65536 is above 65535"),
            HostConfigWriteRejection(key: nil, message: "config file unreadable")
        ])
    }

    // MARK: - The client endpoints

    @Test func getConfigHitsTheConfigPathAndDecodes() async throws {
        let fixtureData = try Self.fixtureData()
        let paths = Mutex<[String]>([])
        let client = Self.stubbed(host: "10.0.9.1") { request in
            paths.withLock { $0.append(request.url!.path) }
            return (200, fixtureData)
        }

        let document = try await client.hostConfig()
        #expect(paths.withLock { $0 } == ["/config"])
        #expect(document.keys.count == 90)
    }

    @Test func getConfigSurfacesA404() async throws {
        let client = Self.stubbed(host: "10.0.9.2") { _ in (404, Data()) }

        do {
            _ = try await client.hostConfig()
            Issue.record("expected a throw")
        } catch let error as NvHTTPError {
            guard case .serverError(404, _) = error else {
                Issue.record("expected serverError(404), got \(error)")
                return
            }
        }
    }

    @Test func postConfigMapsTheThreeProtocolOutcomes() async throws {
        let bodies = Mutex<[Data]>([])
        let statuses = Mutex<[Int]>([200, 409, 400])
        let client = Self.stubbed(host: "10.0.9.3") { request in
            bodies.withLock { $0.append(Self.drainBody(request)) }
            let status = statuses.withLock { $0.removeFirst() }
            switch status {
            case 200: return (200, Data(#"{"config_version": "aa"}"#.utf8))
            case 409: return (409, Data(#"{"config_version": "bb"}"#.utf8))
            default: return (400, Data(#"{"errors": [{"key": "qp", "message": "no"}]}"#.utf8))
            }
        }
        var editor = HostConfigEditor(document: try Self.fixture())
        editor.set("qp", to: .int(30))
        let body = try editor.postBody()

        let written = try await client.postHostConfig(body: body)
        #expect(written == .written(HostConfigWriteReply(configVersion: "aa")))
        let stale = try await client.postHostConfig(body: body)
        #expect(stale == .stale)
        let rejected = try await client.postHostConfig(body: body)
        #expect(rejected == .rejected([HostConfigWriteRejection(key: "qp", message: "no")]))

        // The wire body is what the editor built: token plus dirty keys.
        let sent = try JSONSerialization.jsonObject(with: try #require(
            bodies.withLock { $0.first })) as? [String: Any]
        #expect(sent?["config_version"] as? String
                == "e2cdbb77e23e080d815cd8ac64f08b73f58439aa94b7e5b351d0d2dd7dec208f")
        #expect((sent?["settings"] as? [String: Any])?.keys.sorted() == ["qp"])
    }

    @Test func restartUsesThePairedRestartRoute() async throws {
        let requests = Mutex<[(path: String, method: String, body: Data)]>([])
        let client = Self.stubbed(host: "10.0.9.4") { request in
            requests.withLock {
                $0.append((request.url!.path, request.httpMethod ?? "",
                           Self.drainBody(request)))
            }
            return (200, Data(#"{"status":true}"#.utf8))
        }

        try await client.restartHost()

        let sent = try #require(requests.withLock { $0.first })
        #expect(sent.path == "/restart")
        #expect(sent.method == "POST")
        #expect(try JSONSerialization.jsonObject(with: sent.body) as? [String: Bool]
                == [:])
    }

    // MARK: - Field parsing

    @Test func numericFieldsValidateAgainstTheSchemaRange() throws {
        let document = try Self.fixture()
        let packetSize = try #require(document.key(named: "packetsize"))

        #expect(HostConfigFieldParsing.parse("1400", for: packetSize) == .value(.int(1400)))
        #expect(HostConfigFieldParsing.parse("65536", for: packetSize)
                == .invalid("65536 is outside 0 to 65535."))
        #expect(HostConfigFieldParsing.parse("40 Mbps", for: packetSize)
                == .invalid("40 Mbps is not a whole number."))

        let threads = try #require(document.key(named: "min_threads"))
        #expect(HostConfigFieldParsing.parse("0", for: threads)
                == .invalid("0 is below 1, the smallest value the host takes."))

        let repeatRate = try #require(document.key(named: "key_repeat_frequency"))
        #expect(HostConfigFieldParsing.parse("24.9", for: repeatRate) == .value(.double(24.9)))
    }

    @Test func emptyTextParsesAsResetToDefault() throws {
        let document = try Self.fixture()
        let capture = try #require(document.key(named: "capture"))
        #expect(HostConfigFieldParsing.parse("", for: capture) == .value(.null))
        let packetSize = try #require(document.key(named: "packetsize"))
        #expect(HostConfigFieldParsing.parse("  ", for: packetSize) == .value(.null))
    }

    @Test func structuredFieldsParseTheirWireShapes() throws {
        let document = try Self.fixture()
        let bindings = try #require(document.key(named: "keybindings"))
        #expect(HostConfigFieldParsing.parse("16,160,17,162", for: bindings)
                == .value(.array([.int(16), .int(160), .int(17), .int(162)])))
        guard case .invalid = HostConfigFieldParsing.parse("16,160,17", for: bindings) else {
            Issue.record("an odd count must not parse")
            return
        }

        let origins = try #require(document.key(named: "csrf_allowed_origins"))
        #expect(HostConfigFieldParsing.parse("https://a:1, https://b:2", for: origins)
                == .value(.array([.string("https://a:1"), .string("https://b:2")])))

        let remap = try #require(document.key(named: "dd_mode_remapping"))
        #expect(HostConfigFieldParsing.parse(#"{"mixed": []}"#, for: remap)
                == .value(.object(["mixed": .array([])])))
        guard case .invalid = HostConfigFieldParsing.parse("{broken", for: remap) else {
            Issue.record("junk JSON must not parse")
            return
        }
    }

    // MARK: - Copy

    /// Every row the tab builds carries a plain-English title and description,
    /// so none falls back to its raw config name. Rows come from
    /// `sections(for:)` and `actionKeys(in:)`, which is what keeps the retired
    /// groups out: copy for a key that can never be shown would be copy nobody
    /// could check.
    @Test func copyCoversEveryRenderedKey() throws {
        let document = try Self.fixture()

        // Keys a current Windows host does not serve, and which this fixture
        // carries only because it was recorded from an older one. The three
        // web-UI keys went with the browser settings page;
        // ds5_inputtino_randomize_mac configures the Linux gamepad backend.
        let unserved: Set<String> = ["origin_web_ui_allowed", "csrf_allowed_origins",
                                     "credentials_file", "ds5_inputtino_randomize_mac"]

        let rendered = HostConfigPresentation.sections(for: document).flatMap(\.keys)
            + HostConfigPresentation.actionKeys(in: document)
        #expect(!rendered.isEmpty)
        for key in rendered where !unserved.contains(key.name) {
            #expect(HostConfigCopy.label(for: key.name) != key.name,
                    "no title for \(key.name)")
            #expect(HostConfigCopy.explanation(for: key.name) != nil,
                    "no description for \(key.name)")
        }
    }

    // MARK: - Helpers

    private static func fixtureData() throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "caracal-schema-fixture",
                                                 withExtension: "json",
                                                 subdirectory: "Resources"))
        return try Data(contentsOf: url)
    }

    private static func fixture() throws -> HostConfigDocument {
        try HostConfigDocument.decode(fixtureData())
    }

    private static func stubbed(host: String,
                                handler: @escaping EndpointStub.Handler) -> NvHTTPClient {
        EndpointStub.register(host: host, handler: handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndpointStub.self]
        return NvHTTPClient(address: HostAddress(host: host),
                            credentials: nil,
                            pinnedServerCertDER: nil,
                            urlSession: URLSession(configuration: configuration))
    }

    /// URLProtocol hands a POST body over as a stream, not as `httpBody`.
    private static func drainBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: size)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

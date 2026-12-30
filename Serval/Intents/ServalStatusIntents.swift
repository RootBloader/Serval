import AppIntents
import Foundation
import MoonlightCore

// MARK: - Host status

struct GetHostStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Host Status"
    static let description = IntentDescription("""
        How a host is doing: reachable, paired, and whether a desktop session \
        is active, in the same words the sidebar uses.
        """)

    @Parameter(title: "Host") var host: ServalHostEntity
    /// Probing first is the intent's reason to exist — an automation wants the
    /// current answer, not whatever the last poll left — but a probe costs
    /// seconds, and false reads the cached verdict at once.
    @Parameter(title: "Refresh first", default: true) var refresh: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$host) status") {
            \.$refresh
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let model = try await liveAppModel()
        var record = try hostRecord(for: host, in: model)
        if refresh {
            await model.refresh(record, force: true)
            // The probe can rewrite the record (pair promotion or a captured
            // MAC), so read it back before describing it.
            record = try hostRecord(for: host, in: model)
        }
        let status = model.connectionStatus(for: record)
        var parts = ["\(record.name): \(status.title)"]
        if let detail = status.detail { parts.append(detail) }
        if let info = model.status(for: record).serverInfo {
            parts.append(info.sessionActive ? "desktop session active" : "no desktop session")
        }
        parts.append(record.pairState == .paired ? "paired" : "not paired")
        let text = parts.joined(separator: " · ")
        return .result(value: text, dialog: "\(text)")
    }
}

// MARK: - Extension status

struct GetExtensionStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Extension Status"
    static let description = IntentDescription("""
        The state of Serval's WiFi FastLane daemon and the Caracal Crate \
        drive, as the Extensions tab reports them. Read-only: the real \
        switches live in System Settings.
        """)

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let fastlane = FastlaneStatus()
        await fastlane.reload()
        let crate = CrateDriveStatus()
        await crate.reload()
        let text = "WiFi FastLane: \(Self.label(fastlane.state)) — \(fastlane.detail) | "
            + "Caracal Crate: \(Self.label(crate.state)) — \(crate.detail)"
        return .result(value: text, dialog: "\(text)")
    }

    private static func label(_ state: FastlaneStatus.State) -> String {
        switch state {
        case .notInstalled: "not installed"
        case .needsApproval: "needs approval"
        case .enabled: "on"
        case .notResponding: "not responding"
        }
    }

    private static func label(_ state: CrateDriveStatus.State) -> String {
        switch state {
        case .notEnabled: "off"
        case .notInstalled: "not installed"
        case .otherCopy: "wrong copy"
        case .enabled: "on"
        }
    }
}

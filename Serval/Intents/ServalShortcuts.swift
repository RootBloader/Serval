import AppIntents

/// The zero-setup App Shortcuts, shown in Spotlight and Siri without building a
/// Shortcut first. The other intents are actions in the Shortcuts app; scripts
/// reach them through `serval://` URLs (`ControlURL.swift`).
struct ServalShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartStreamIntent(),
            phrases: ["Start a \(.applicationName) stream", "Stream with \(.applicationName)"],
            shortTitle: "Start Stream",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: StopStreamIntent(),
            phrases: ["Stop the \(.applicationName) stream"],
            shortTitle: "Stop Stream",
            systemImageName: "stop.fill"
        )
        AppShortcut(
            intent: WakeHostIntent(),
            phrases: ["Wake a host with \(.applicationName)", "\(.applicationName) wake host"],
            shortTitle: "Wake Host",
            systemImageName: "power"
        )
        AppShortcut(
            intent: GetDiagnosticsIntent(),
            phrases: ["Get \(.applicationName) diagnostics"],
            shortTitle: "Get Diagnostics",
            systemImageName: "gauge"
        )
    }
}

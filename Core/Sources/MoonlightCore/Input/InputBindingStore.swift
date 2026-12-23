import Foundation

/// JSON persistence for ``InputBindings``, beside `hosts.json` in Application
/// Support.
///
/// Synchronous rather than an actor, unlike `HostStore`. The whole document is
/// a few hundred bytes, it is read once at launch and written when somebody
/// changes a chord in Settings, and the caller is always the main actor. An
/// actor here would buy nothing and would make every Settings control await.
public struct InputBindingStore: Sendable {
    private let fileURL: URL
    private let directory: URL

    /// - Parameter directory: Where `bindings.json` lives. Pass nil for the
    ///   default Application Support location.
    public init(directory: URL? = nil) {
        let resolved = directory
            ?? URL.applicationSupportDirectory.appending(path: "Serval", directoryHint: .isDirectory)
        self.directory = resolved
        self.fileURL = resolved.appending(path: "bindings.json")
    }

    /// Reads the document. A missing or unreadable file gives the shipped
    /// defaults rather than an error: a user with a corrupt bindings file still
    /// needs a way to release the pointer.
    public func load() -> InputBindings {
        guard let data = try? Data(contentsOf: fileURL),
              var stored = try? JSONDecoder().decode(InputBindings.self, from: data) else {
            return InputBindings()
        }
        // An action added by a later version of Serval has no stored chord, so
        // it would arrive unbound and the editor would show it blank. Filling
        // from the shipped defaults is what makes a new action work on upgrade
        // without a migration step.
        for (action, chord) in InputActionID.shippedDefaults where stored.globalDefaults[action] == nil {
            stored.globalDefaults[action] = chord
        }
        stored.schemaVersion = InputBindings.currentSchemaVersion
        return stored
    }

    /// Writes the document, creating the directory if this is the first save.
    public func save(_ bindings: InputBindings) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(bindings).write(to: fileURL, options: .atomic)
    }
}

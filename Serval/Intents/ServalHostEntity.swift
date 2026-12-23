import AppIntents
import Foundation
import MoonlightCore

/// A host on Serval's list, as an App Intents entity so intents can take one
/// and Spotlight and Shortcuts can autocomplete it: "Stream Desktop on GAMING-PC."
struct ServalHostEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Host"
    static let defaultQuery = ServalHostQuery()

    var id: UUID
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

/// Suggests and resolves hosts. Reads the host store directly rather than the
/// live model, so Spotlight can list and match hosts even when Serval is not
/// running.
struct ServalHostQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [ServalHostEntity] {
        try await allHosts().filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [ServalHostEntity] {
        try await allHosts().filter { $0.name.localizedCaseInsensitiveContains(string) }
    }

    func suggestedEntities() async throws -> [ServalHostEntity] {
        try await allHosts()
    }

    private func allHosts() async throws -> [ServalHostEntity] {
        let store = HostStore()
        try await store.load()
        return await store.all().map { ServalHostEntity(id: $0.id, name: $0.name) }
    }
}

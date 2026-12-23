import Foundation
import Testing
@testable import MoonlightCore

/// Action keys: the schema rows that are commands rather than stored values.
///
/// The host declares them with `"type": "action"`, and the whole row is a
/// button. Pressing it posts that one key and nothing else; the host runs it
/// and persists nothing, so there is no value to show, no default to fall back
/// to and nothing to stage.
///
/// Untested until now, and the gap showed: the "Run" button that drives this
/// path was never wired to the row, so `HostConfigEditor.commandBody` had no
/// caller in the app at all.
@Suite struct HostConfigActionTests {

    /// The schema decides what an action is, not the client.
    @Test func aKeyTypedActionIsAnAction() throws {
        let document = try Self.documentWithAction()
        let restart = try #require(document.key(named: "restart"))
        #expect(restart.type == .action)
        #expect(restart.isAction)
        // And an ordinary key beside it is not, so the flag is reading the
        // type rather than being true for everything in this document.
        #expect(try #require(document.key(named: "upnp")).isAction == false)
    }

    /// An action is never editable, which is what keeps it out of the text
    /// fields and pickers: the row draws a button instead.
    @Test func anActionIsNeverEditable() throws {
        let document = try Self.documentWithAction()
        let restart = try #require(document.key(named: "restart"))
        #expect(!HostConfigPresentation.isEditable(restart))
    }

    /// One key, set to true, alongside the version token. Anything else in the
    /// body would apply a setting the user never pressed Apply for.
    @Test func theCommandBodyCarriesOnlyThatKey() throws {
        let editor = HostConfigEditor(document: try Self.documentWithAction())

        let body = try JSONSerialization.jsonObject(with: editor.commandBody(for: "restart"))
        let root = try #require(body as? [String: Any])
        #expect(root["config_version"] as? String == editor.document.configVersion)
        let settings = try #require(root["settings"] as? [String: Any])
        #expect(settings.count == 1)
        #expect(settings["restart"] as? Bool == true)
    }

    /// Staged edits are not this button's to send. A command posted while
    /// something is staged carries the command alone, so pressing Run cannot
    /// quietly apply half-finished work sitting in the form.
    @Test func stagedEditsDoNotRideAlongWithACommand() throws {
        var editor = HostConfigEditor(document: try Self.documentWithAction())
        editor.set("upnp", to: .bool(true))

        let body = try JSONSerialization.jsonObject(with: editor.commandBody(for: "restart"))
        let settings = try #require((body as? [String: Any])?["settings"] as? [String: Any])
        #expect(settings.count == 1)
        #expect(settings["upnp"] == nil)
        // Still staged afterwards: the command did not consume them either.
        #expect(editor.dirtyKeys == ["upnp"])
    }

    /// An action never joins the dirty set, so pressing Run leaves the apply
    /// bar's pending count exactly where it was.
    @Test func stagingAnActionIsRefused() throws {
        var editor = HostConfigEditor(document: try Self.documentWithAction())
        editor.set("restart", to: .bool(true))

        #expect(editor.dirtyKeys.isEmpty)
        #expect(!editor.isDirty)
    }

    /// A document carrying one action key and one ordinary key beside it.
    private static func documentWithAction() throws -> HostConfigDocument {
        let json = """
        {
          "schema_version": 1,
          "config_version": "abc123",
          "keys": [
            {"name": "upnp", "type": "bool", "group": "network",
             "effect": "restart", "default": false},
            {"name": "restart", "type": "action", "group": "network",
             "effect": "restart"}
          ],
          "values": {"upnp": "false"},
          "enums": {}
        }
        """
        return try HostConfigDocument.decode(Data(json.utf8))
    }
}

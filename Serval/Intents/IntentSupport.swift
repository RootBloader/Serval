import AppIntents
import Foundation
import MoonlightCore

extension AppModel {
    /// The running model, so an App Intent's `perform()` can reach live app
    /// state: the host list, the active stream, and pairing. Weak so it follows
    /// the app's own lifecycle rather than pinning the model alive.
    @MainActor static weak var live: AppModel?

    /// Builds the model and records it as ``live`` in the same step, so an
    /// intent can reach it from the moment the app is constructed, before any
    /// window appears. ``ServalApp`` builds its model through this; a cold
    /// launch to run an intent still gets a live reference.
    @MainActor static func makeLive() -> AppModel {
        let model = AppModel()
        live = model
        return model
    }
}

/// Reaches the running model, waiting briefly in case an intent fired during a
/// cold launch, before the window has set ``AppModel/live``. For a running app
/// (the harness, or a stream already on screen) it returns at once.
///
/// Existing is not the same as loaded: the model object is built before any
/// window, but its host list and identity are read asynchronously. Awaiting
/// ``AppModel/start()`` here is what makes `hostNotFound` truthful on a cold
/// launch — without it, an intent could resolve a host entity straight off
/// disk and then be told that same host was not on the (still empty) list.
@MainActor
func liveAppModel() async throws -> AppModel {
    for _ in 0..<30 {
        if let model = AppModel.live {
            await model.start()
            return model
        }
        try? await Task.sleep(for: .milliseconds(100))
    }
    throw ServalIntentError.notReady
}

/// Finds a host record by the entity's id, or throws a user-facing error.
@MainActor
func hostRecord(for host: ServalHostEntity, in model: AppModel) throws -> HostRecord {
    guard let record = model.hosts.first(where: { $0.id == host.id }) else {
        throw ServalIntentError.hostNotFound(host.name)
    }
    return record
}

enum ServalIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady
    case hostNotFound(String)
    case noActiveStream
    case streamStarting
    case alreadyStreaming
    case streamEnded
    case cannotReconnect
    /// The wake could not even be attempted; carries the model's reason.
    case wakeUnavailable(String)
    /// The packets could not be written to any socket.
    case wakeSendFailed(String)
    /// A configure-style intent ran with every field empty. Reporting success
    /// for it would teach an automation that a no-op "worked".
    case nothingToConfigure
    /// A configure-style intent was given values that must not be saved;
    /// carries the specific problem. Thrown before anything is written.
    case invalidConfiguration(String)
    case needsAdvancedProfiling
    case noClip

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: "Serval isn't ready yet. Open it and try again."
        case .hostNotFound(let name): "\(name) isn't on Serval's host list."
        case .noActiveStream: "No stream is running."
        case .streamStarting: "The stream is still starting."
        case .alreadyStreaming: "A stream is already on screen; stop it first, or reconnect it if it has ended."
        case .streamEnded: "The stream has ended."
        case .cannotReconnect: "This stream can't be reconnected; stop it and start a new one."
        case .wakeUnavailable(let reason): "\(reason)"
        case .wakeSendFailed(let message): "The wake packets could not be sent: \(message)"
        case .nothingToConfigure: "Nothing to configure: set at least one field."
        case .invalidConfiguration(let problem): "\(problem)"
        case .needsAdvancedProfiling: "Turn on Advanced profiling first."
        case .noClip: "No clip is saved. Record one while a stream is running."
        }
    }
}

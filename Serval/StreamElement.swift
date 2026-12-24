import AppIntents
import MoonlightCore
import SwiftUI

/// Parts of the stream window that Advanced Profiling can leave out, to measure
/// what each one costs. The statistics overlay & Caracal Chat have settings of
/// their own.
enum StreamElement: String, CaseIterable, AppEnum {
    case hostList = "hostlist"
    case titleBar = "titlebar"
    case hints

    var label: String {
        switch self {
        case .hostList: "Hidden host list"
        case .titleBar: "Title bar backing"
        case .hints: "Pointer hints & alerts"
        }
    }

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Stream Window Part"
    static let caseDisplayRepresentations: [StreamElement: DisplayRepresentation] = [
        .hostList: "Hidden host list",
        .titleBar: "Title bar backing", .hints: "Pointer hints & alerts",
    ]
}

/// The rows Settings adds under Advanced profiling while it's on.
struct ProfilingControls: View {
    @Bindable var preferences: StreamPreferences
    @State private var isWorking = false
    @State private var result: String?
    @State private var hasClip = StreamClip.isSaved

    var body: some View {
        ForEach(StreamElement.allCases, id: \.self) { element in
            Toggle(element.label, isOn: Binding(
                get: { !preferences.hiddenElements.contains(element) },
                set: { shown in
                    if shown { preferences.hiddenElements.remove(element) }
                    else { preferences.hiddenElements.insert(element) }
                }))
        }
        note("Turn a part off to measure what drawing it costs. They all come back when Serval restarts.")

        HStack {
            Button("Record Clip") {
                run { "Saved \(try await $0.recordClip().summary)." }
            }
            .disabled(AppModel.live?.activeStream?.phase.isStreaming != true)
            Button("Play Clip") {
                run { "Playing \(try await $0.playClip().summary)." }
            }
            .disabled(!hasClip || AppModel.live?.activeStream != nil)
            Button("Delete Clip") {
                try? FileManager.default.removeItem(at: StreamClip.defaultURL)
                hasClip = StreamClip.isSaved
                result = nil
            }
            .disabled(!hasClip)
        }
        .disabled(isWorking)
        note(result ?? "Saves five seconds of the stream's video, then plays it on a loop without a host. The clip shows what was on screen & stays on this Mac.")
    }

    private func run(_ action: @escaping @MainActor (AppModel) async throws -> String) {
        guard let model = AppModel.live else { return }
        isWorking = true
        Task {
            do { result = try await action(model) } catch {
                result = (error as? ServalIntentError).map {
                    String(localized: $0.localizedStringResource)
                } ?? error.localizedDescription
            }
            hasClip = StreamClip.isSaved
            isWorking = false
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

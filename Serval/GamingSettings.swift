import AppKit
import MoonlightCore
import Observation
import SwiftUI

/// The controllers that are plugged in right now, shown inside Controls.
///
/// Host-side switches (framegen, capture method) are not here: they live in
/// the Host setup tab, which renders them from the schema the host serves,
/// so this tab does not carry placeholder duplicates of them. macOS Game Mode
/// is not here either: Serval no longer declares itself a game, so there is
/// nothing to switch.
struct ControllerSettings: View {
    @State private var controllers = ConnectedControllers()

    var body: some View {
        SettingsCard(title: "Controllers",
                     footer: "Up to sixteen at once. Each keeps its player number for as long as it stays connected, and the host is told what each pad can actually do rather than being handed a guess.") {
                if controllers.devices.isEmpty {
                    Text("No controllers connected. Plug one in or pair it over Bluetooth and it appears here, and in a stream that is already running, without anything being restarted.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(12)
                } else {
                    ForEach(Array(controllers.devices.enumerated()), id: \.element.id) { index, device in
                        ControllerRow(device: device,
                                      isSelected: controllers.selectedID == device.id,
                                      select: { controllers.selectedID = device.id },
                                      test: { controllers.testRumble(device.id) })
                        if index < controllers.devices.count - 1 {
                            Divider().opacity(0.5)
                        }
                    }
                }
        }
        .onAppear { controllers.start() }
        .onDisappear { controllers.stop() }
    }
}

/// One pad, showing only what it says it has.
///
/// Rows for capabilities a controller does not report are absent rather than
/// disabled: a greyed-out rumble row on a pad with no motors reads as something
/// broken, and an absent one reads as a pad without motors.
private struct ControllerRow: View {
    let device: ConnectedControllers.Device
    let isSelected: Bool
    var select: () -> Void
    var test: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "gamecontroller.fill")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name)
                    Text("Player \(device.playerIndex) \u{00B7} \(device.transport)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let battery = device.batteryDescription {
                    Text(battery)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if isSelected {
                let features = device.features
                if !features.isEmpty {
                    Text(features.joined(separator: " \u{00B7} "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if device.hasRumble {
                    Button("Test rumble", action: test)
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }
}

/// Watches GameController for Settings alone.
///
/// Its own source rather than a window into the streaming one. The streaming
/// path lives inside the session and only exists while a stream runs, and this
/// list has to work with nothing connected to anything. It reads and never
/// sends, apart from the rumble test, which is a button somebody pressed.
@MainActor
@Observable
final class ConnectedControllers {
    struct Device: Identifiable, Equatable {
        var id: ControllerDeviceID
        var name: String
        var playerIndex: Int
        var transport: String
        var capabilities: ControllerCapabilities
        var batteryDescription: String?

        var hasRumble: Bool { capabilities.contains(.rumble) }

        /// Only what the pad actually reports.
        var features: [String] {
            var found: [String] = []
            if capabilities.contains(.analogTriggers) { found.append("Analog triggers") }
            if capabilities.contains(.rumble) { found.append("Rumble") }
            if capabilities.contains(.triggerRumble) { found.append("Trigger rumble") }
            if capabilities.contains(.touchpad) { found.append("Touchpad") }
            if capabilities.contains(.secondTouchpad) { found.append("Second touchpad") }
            if capabilities.contains(.gyroscope) { found.append("Gyroscope") }
            if capabilities.contains(.accelerometer) { found.append("Accelerometer") }
            if capabilities.contains(.rgbLED) { found.append("Light") }
            return found
        }
    }

    private(set) var devices: [Device] = []
    var selectedID: ControllerDeviceID?

    private var source: GameControllerSource?

    func start() {
        // Battery and capabilities are what this list shows, and neither
        // changes at stick rate. Redrawing Settings sixty times a second would
        // be pointless, so this source is built never to install the
        // per-sample handlers and the three closures below are never called.
        guard source == nil else { return }
        let source = GameControllerSource(deliversInput: false)
        self.source = source
        source.setHandlers(ControllerSourceHandlers(
            connected: { [weak self] _ in Task { @MainActor in self?.refresh() } },
            disconnected: { [weak self] _ in Task { @MainActor in self?.refresh() } },
            inputChanged: { _, _, _ in },
            motionChanged: { _, _ in },
            touchChanged: { _, _ in }))
        refresh()
    }

    func stop() {
        source?.setHandlers(nil)
        source = nil
    }

    func testRumble(_ id: ControllerDeviceID) {
        source?.rumble(deviceID: id, lowFrequency: .max / 2, highFrequency: .max / 2)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.source?.rumble(deviceID: id, lowFrequency: 0, highFrequency: 0)
        }
    }

    private func refresh() {
        guard let source else { return }
        devices = source.currentDevices.enumerated().map { index, device in
            Device(id: device.id,
                   name: GameControllerNames.name(for: device.identity.type),
                   playerIndex: index + 1,
                   transport: device.battery == nil ? "Wired" : "Wireless",
                   capabilities: device.identity.capabilities,
                   batteryDescription: Self.battery(device.battery))
        }
        if let selectedID, !devices.contains(where: { $0.id == selectedID }) {
            self.selectedID = nil
        }
        if selectedID == nil {
            selectedID = devices.first?.id
        }
    }

    private static func battery(_ state: ControllerBatteryState?) -> String? {
        guard let state else { return nil }
        switch state.status {
        case .charging: return "Charging \(state.percentage)%"
        case .notCharging: return "Not charging \(state.percentage)%"
        case .full: return "Full"
        case .discharging: return "\(state.percentage)%"
        case .notPresent, .unknown: return nil
        }
    }
}

private enum GameControllerNames {
    static func name(for type: MoonlightControllerType) -> String {
        switch type {
        case .xbox: "Xbox controller"
        case .playStation: "PlayStation controller"
        case .nintendo: "Nintendo controller"
        case .unknown: "Controller"
        }
    }
}

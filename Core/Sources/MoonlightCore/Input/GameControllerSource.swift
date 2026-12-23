import CoreHaptics
import Foundation
import GameController
import Synchronization

/// Adapts Apple's GameController objects to the hardware-free controller
/// boundary used by `ControllerInputManager`.
///
/// `GCController`, its profiles, CoreHaptics engines, and notification tokens
/// have no useful Sendable declarations. This wrapper is `@unchecked
/// Sendable` because every GameController/CoreHaptics property access is made
/// while `storage` is locked. The access paths are: notification delivery,
/// `currentDevices`, GameController input/motion/touch handlers, the three
/// host-feedback methods, and `setHandlers(nil)` cleanup. Observer tokens are
/// installed or moved out under the lock, then removed only after storage no
/// longer owns them. User callbacks are copied under the lock and invoked
/// only after it is released.
public final class GameControllerSource: ControllerSource, @unchecked Sendable {
    private struct TouchObservation {
        var active = false
        var x: Float = 0
        var y: Float = 0
    }

    /// Stored only inside `storage`; see the class-level access-path proof.
    private final class Record: @unchecked Sendable {
        let id: ControllerDeviceID
        let controller: GCController
        let feedback: PreparedControllerFeedback
        let touchpads: [GCControllerTouchpad]
        var accelerometerRate: UInt16 = 0
        var gyroscopeRate: UInt16 = 0
        var dualSenseTouches = [TouchObservation(), TouchObservation()]

        init(id: ControllerDeviceID,
             controller: GCController,
             feedback: PreparedControllerFeedback,
             touchpads: [GCControllerTouchpad]) {
            self.id = id
            self.controller = controller
            self.feedback = feedback
            self.touchpads = touchpads
        }
    }

    /// Reference storage prevents Objective-C references from being transferred
    /// out of an `inout sending` mutex region; the mutex still guards every
    /// property access.
    private final class Storage: @unchecked Sendable {
        var nextID: UInt64 = 1
        var records: [ObjectIdentifier: Record] = [:]
        var handlers: ControllerSourceHandlers?
        var observers: [NSObjectProtocol] = []
    }

    private let storage = Mutex(Storage())

    /// Whether the GameController input, motion, and touch handlers are
    /// installed at all.
    ///
    /// A stream needs every sample. A list of connected pads does not: it shows
    /// battery and capabilities, and neither changes at stick rate. Leaving the
    /// handlers installed for such a reader costs a lock, a read of every button
    /// and axis, a battery read, and two touchpad profile lookups on every
    /// sample, at 60 Hz to 250 Hz depending on the pad, to hand the result to a
    /// closure that does nothing. False skips installing them, so none of that
    /// work happens. Connect and disconnect delivery is unaffected, and so is
    /// the system-gesture state `attach` sets on every element.
    private let deliversInput: Bool

    public init(deliversInput: Bool = true) {
        self.deliversInput = deliversInput
    }

    public var currentDevices: [ControllerDevice] {
        storage.withLock { storage in
            GCController.controllers().compactMap { controller in
                guard let record = ensureRecord(for: controller, storage: storage) else {
                    return nil
                }
                return snapshot(record)
            }
        }
    }

    public func setHandlers(_ handlers: ControllerSourceHandlers?) {
        if let handlers {
            let needsObservers = storage.withLock { storage -> Bool in
                storage.handlers = handlers
                return storage.observers.isEmpty
            }
            guard needsObservers else { return }

            let center = NotificationCenter.default
            let connected = center.addObserver(
                forName: .GCControllerDidConnect,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let controller = notification.object as? GCController else { return }
                self?.controllerConnected(controller)
            }
            let disconnected = center.addObserver(
                forName: .GCControllerDidDisconnect,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let controller = notification.object as? GCController else { return }
                self?.controllerDisconnected(controller)
            }

            let shouldRemove = storage.withLock { storage -> Bool in
                guard storage.handlers != nil else { return true }
                storage.observers = [connected, disconnected]
                return false
            }
            if shouldRemove {
                center.removeObserver(connected)
                center.removeObserver(disconnected)
            }
            return
        }

        let observers = storage.withLock { storage -> [NSObjectProtocol] in
            storage.handlers = nil
            let observers = storage.observers
            storage.observers.removeAll(keepingCapacity: true)
            for record in storage.records.values {
                detach(record)
            }
            storage.records.removeAll(keepingCapacity: true)
            return observers
        }
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
    }

    public func setMotionState(deviceID: ControllerDeviceID,
                               type: ControllerMotionType,
                               reportRateHz: UInt16) {
        storage.withLock { storage in
            guard let record = storage.records.values.first(where: { $0.id == deviceID }),
                  let motion = record.controller.motion else { return }
            switch type {
            case .accelerometer:
                record.accelerometerRate = reportRateHz
            case .gyroscope:
                record.gyroscopeRate = reportRateHz
            }

            // Controllers that require explicit activation stay off unless at
            // least one host-requested report type is enabled. Controllers
            // that do not require it manage their own sensor power state.
            if motion.sensorsRequireManualActivation {
                motion.sensorsActive =
                    record.accelerometerRate != 0 || record.gyroscopeRate != 0
            }
        }
    }

    public func rumble(deviceID: ControllerDeviceID,
                       lowFrequency: UInt16,
                       highFrequency: UInt16) {
        storage.withLock { storage in
            guard let record = storage.records.values.first(where: { $0.id == deviceID }) else {
                return
            }
            record.feedback.rumble(lowFrequency: lowFrequency, highFrequency: highFrequency)
        }
    }

    public func rumbleTriggers(deviceID: ControllerDeviceID, left: UInt16, right: UInt16) {
        storage.withLock { storage in
            guard let record = storage.records.values.first(where: { $0.id == deviceID }) else {
                return
            }
            record.feedback.rumbleTriggers(left: left, right: right)
        }
    }

    public func setLED(deviceID: ControllerDeviceID,
                       red: UInt8,
                       green: UInt8,
                       blue: UInt8) {
        storage.withLock { storage in
            guard let record = storage.records.values.first(where: { $0.id == deviceID }),
                  let light = record.controller.light else { return }
            // GCColor is immutable, so replacing it is the one unavoidable
            // allocation on this feedback path.
            light.color = GCColor(red: Float(red) / 255,
                                  green: Float(green) / 255,
                                  blue: Float(blue) / 255)
        }
    }

    // MARK: Connection lifecycle

    private func controllerConnected(_ controller: GCController) {
        let delivery = storage.withLock {
            storage -> (ControllerSourceHandlers, ControllerDevice)? in
            guard let handlers = storage.handlers,
                  let record = ensureRecord(for: controller, storage: storage) else {
                return nil
            }
            return (handlers, snapshot(record))
        }
        guard let (handlers, device) = delivery else { return }
        handlers.connected(device)
    }

    private func controllerDisconnected(_ controller: GCController) {
        let delivery = storage.withLock {
            storage -> (ControllerSourceHandlers?, ControllerDeviceID)? in
            guard let record = storage.records.removeValue(
                forKey: ObjectIdentifier(controller)
            ) else {
                return nil
            }
            detach(record)
            return (storage.handlers, record.id)
        }
        guard let (handlers, id) = delivery else { return }
        handlers?.disconnected(id)
    }

    private func ensureRecord(for controller: GCController,
                              storage: Storage) -> Record? {
        let key = ObjectIdentifier(controller)
        if let existing = storage.records[key] { return existing }
        guard controller.extendedGamepad != nil else { return nil }

        let id = ControllerDeviceID(rawValue: storage.nextID)
        storage.nextID &+= 1
        if storage.nextID == 0 { storage.nextID = 1 }

        let touchpads = uniqueTouchpads(controller.physicalInputProfile)
        let record = Record(id: id,
                            controller: controller,
                            feedback: PreparedControllerFeedback(controller: controller),
                            touchpads: touchpads)
        storage.records[key] = record
        attach(record)
        return record
    }

    private func attach(_ record: Record) {
        let controller = record.controller
        for element in controller.physicalInputProfile.allElements {
            element.preferredSystemGestureState = .disabled
        }

        // Taking the pad away from the system's own gestures is about who owns
        // the hardware and applies either way; only the per-sample delivery
        // below is optional.
        guard deliversInput else { return }

        controller.extendedGamepad?.valueChangedHandler = {
            [weak self, weak controller] _, _ in
            guard let controller else { return }
            self?.gamepadChanged(controller)
        }
        controller.motion?.valueChangedHandler = {
            [weak self, weak controller] motion in
            guard let controller else { return }
            self?.motionChanged(controller, motion: motion)
        }

        for (index, touchpad) in record.touchpads.enumerated() {
            let touchpadIndex = UInt8(index)
            touchpad.touchDown = { [weak self, weak controller] _, x, y, _, _ in
                guard let controller else { return }
                self?.explicitTouchChanged(controller,
                                           phase: .down,
                                           touchpadIndex: touchpadIndex,
                                           x: x,
                                           y: y)
            }
            touchpad.touchMoved = { [weak self, weak controller] _, x, y, _, _ in
                guard let controller else { return }
                self?.explicitTouchChanged(controller,
                                           phase: .move,
                                           touchpadIndex: touchpadIndex,
                                           x: x,
                                           y: y)
            }
            touchpad.touchUp = { [weak self, weak controller] _, x, y, _, _ in
                guard let controller else { return }
                self?.explicitTouchChanged(controller,
                                           phase: .up,
                                           touchpadIndex: touchpadIndex,
                                           x: x,
                                           y: y)
            }
        }
    }

    private func detach(_ record: Record) {
        let controller = record.controller
        // Only a source that installed the handlers takes them off. The
        // Settings controller list builds its own source with `deliversInput`
        // false while a stream's source can be live on the same `GCController`
        // objects, and each of these properties holds one closure for the whole
        // process. Clearing them from the list source, which happens when the
        // Gaming tab is closed, silenced the pad in a running stream.
        if deliversInput {
            controller.extendedGamepad?.valueChangedHandler = nil
            if let motion = controller.motion {
                motion.valueChangedHandler = nil
                if motion.sensorsRequireManualActivation {
                    motion.sensorsActive = false
                }
            }
            for touchpad in record.touchpads {
                touchpad.touchDown = nil
                touchpad.touchMoved = nil
                touchpad.touchUp = nil
            }
        }
        for element in controller.physicalInputProfile.allElements {
            element.preferredSystemGestureState = .enabled
        }
        record.feedback.stop()
    }

    // MARK: Input delivery

    private func gamepadChanged(_ controller: GCController) {
        let delivery = storage.withLock {
            storage -> (ControllerSourceHandlers,
                        ControllerDeviceID,
                        ControllerInputState,
                        ControllerBatteryState?,
                        ControllerTouchContact?,
                        ControllerTouchContact?)? in
            guard let handlers = storage.handlers,
                  let record = storage.records[ObjectIdentifier(controller)] else {
                return nil
            }
            let first = inferredDualSenseTouch(record: record, contactIndex: 0)
            let second = inferredDualSenseTouch(record: record, contactIndex: 1)
            return (handlers,
                    record.id,
                    inputState(controller),
                    batteryState(controller),
                    first,
                    second)
        }
        guard let delivery else { return }
        delivery.0.inputChanged(delivery.1, delivery.2, delivery.3)
        if let first = delivery.4 { delivery.0.touchChanged(delivery.1, first) }
        if let second = delivery.5 { delivery.0.touchChanged(delivery.1, second) }
    }

    private func motionChanged(_ controller: GCController, motion: GCMotion) {
        let delivery = storage.withLock {
            storage -> (ControllerSourceHandlers,
                        ControllerDeviceID,
                        ControllerMotionSample?,
                        ControllerMotionSample?)? in
            guard let handlers = storage.handlers,
                  let record = storage.records[ObjectIdentifier(controller)] else {
                return nil
            }
            let timestamp = DispatchTime.now().uptimeNanoseconds
            let accelerometer: ControllerMotionSample? =
                record.accelerometerRate == 0 ? nil :
                    ControllerMotionSample(type: .accelerometer,
                                           x: motion.acceleration.x,
                                           y: motion.acceleration.y,
                                           z: motion.acceleration.z,
                                           timestampNanoseconds: timestamp)
            let gyroscope: ControllerMotionSample? =
                record.gyroscopeRate == 0 || !motion.hasRotationRate ? nil :
                    ControllerMotionSample(type: .gyroscope,
                                           x: motion.rotationRate.x,
                                           y: motion.rotationRate.y,
                                           z: motion.rotationRate.z,
                                           timestampNanoseconds: timestamp)
            return (handlers, record.id, accelerometer, gyroscope)
        }
        guard let delivery else { return }
        if let accelerometer = delivery.2 {
            delivery.0.motionChanged(delivery.1, accelerometer)
        }
        if let gyroscope = delivery.3 {
            delivery.0.motionChanged(delivery.1, gyroscope)
        }
    }

    private func explicitTouchChanged(_ controller: GCController,
                                      phase: ControllerTouchPhase,
                                      touchpadIndex: UInt8,
                                      x: Float,
                                      y: Float) {
        let delivery = storage.withLock {
            storage -> (ControllerSourceHandlers, ControllerDeviceID)? in
            guard let handlers = storage.handlers,
                  let record = storage.records[ObjectIdentifier(controller)] else {
                return nil
            }
            return (handlers, record.id)
        }
        guard let delivery else { return }
        delivery.0.touchChanged(
            delivery.1,
            .gameController(phase: phase,
                            touchpadIndex: touchpadIndex,
                            contactIndex: 0,
                            x: x,
                            y: y))
    }

    /// DualShock and DualSense expose two contacts as direction pads rather
    /// than `GCControllerTouchpad`, so GameController provides no explicit
    /// touch state. As Apple's own Moonlight client does, zero/zero is treated
    /// as contact-up and nonzero as contact-down/move.
    private func inferredDualSenseTouch(record: Record,
                                        contactIndex: Int) -> ControllerTouchContact? {
        let profile = record.controller.physicalInputProfile
        let name = contactIndex == 0
            ? GCInputDualShockTouchpadOne
            : GCInputDualShockTouchpadTwo
        guard let touch = profile.dpads[name] else { return nil }
        let x = touch.xAxis.value
        let y = touch.yAxis.value
        let active = x != 0 || y != 0
        let previous = record.dualSenseTouches[contactIndex]
        let phase: ControllerTouchPhase?
        if !previous.active, active {
            phase = .down
        } else if previous.active, !active {
            phase = .up
        } else if active, previous.x != x || previous.y != y {
            phase = .move
        } else {
            phase = nil
        }
        record.dualSenseTouches[contactIndex] = TouchObservation(active: active, x: x, y: y)
        guard let phase else { return nil }
        return .gameController(phase: phase,
                               touchpadIndex: 0,
                               contactIndex: UInt8(contactIndex),
                               x: x,
                               y: y)
    }

    // MARK: Snapshots

    private func snapshot(_ record: Record) -> ControllerDevice {
        ControllerDevice(id: record.id,
                         identity: identity(record),
                         state: inputState(record.controller),
                         battery: batteryState(record.controller))
    }

    private func inputState(_ controller: GCController) -> ControllerInputState {
        guard let gamepad = controller.extendedGamepad else { return .zero }
        let profile = controller.physicalInputProfile
        var buttons: ControllerButtons = []

        set(&buttons, .a, gamepad.buttonA.isPressed)
        set(&buttons, .b, gamepad.buttonB.isPressed)
        set(&buttons, .x, gamepad.buttonX.isPressed)
        set(&buttons, .y, gamepad.buttonY.isPressed)
        set(&buttons, .dpadUp, gamepad.dpad.up.isPressed)
        set(&buttons, .dpadDown, gamepad.dpad.down.isPressed)
        set(&buttons, .dpadLeft, gamepad.dpad.left.isPressed)
        set(&buttons, .dpadRight, gamepad.dpad.right.isPressed)
        set(&buttons, .leftShoulder, gamepad.leftShoulder.isPressed)
        set(&buttons, .rightShoulder, gamepad.rightShoulder.isPressed)
        set(&buttons, .menu, gamepad.buttonMenu.isPressed)
        set(&buttons, .options, gamepad.buttonOptions?.isPressed == true)
        set(&buttons, .home, gamepad.buttonHome?.isPressed == true)
        set(&buttons, .leftThumbstick, gamepad.leftThumbstickButton?.isPressed == true)
        set(&buttons, .rightThumbstick, gamepad.rightThumbstickButton?.isPressed == true)
        set(&buttons, .paddle1, profile.buttons[GCInputXboxPaddleOne]?.isPressed == true)
        set(&buttons, .paddle2, profile.buttons[GCInputXboxPaddleTwo]?.isPressed == true)
        set(&buttons, .paddle3, profile.buttons[GCInputXboxPaddleThree]?.isPressed == true)
        set(&buttons, .paddle4, profile.buttons[GCInputXboxPaddleFour]?.isPressed == true)
        set(&buttons, .miscellaneous, profile.buttons[GCInputButtonShare]?.isPressed == true)
        set(&buttons,
            .touchpadClick,
            profile.buttons[GCInputDualShockTouchpadButton]?.isPressed == true)

        return ControllerInputState(
            buttons: buttons,
            leftTrigger: gamepad.leftTrigger.value,
            rightTrigger: gamepad.rightTrigger.value,
            leftStickX: gamepad.leftThumbstick.xAxis.value,
            leftStickY: gamepad.leftThumbstick.yAxis.value,
            rightStickX: gamepad.rightThumbstick.xAxis.value,
            rightStickY: gamepad.rightThumbstick.yAxis.value)
    }

    private func identity(_ record: Record) -> ControllerIdentity {
        let controller = record.controller
        guard let gamepad = controller.extendedGamepad else {
            return ControllerIdentity(type: .unknown,
                                      supportedButtons: [],
                                      capabilities: [])
        }
        let profile = controller.physicalInputProfile
        var buttons: ControllerButtons = [
            .a, .b, .x, .y,
            .dpadUp, .dpadDown, .dpadLeft, .dpadRight,
            .leftShoulder, .rightShoulder, .menu
        ]
        if gamepad.buttonOptions != nil { buttons.insert(.options) }
        if gamepad.buttonHome != nil { buttons.insert(.home) }
        if gamepad.leftThumbstickButton != nil { buttons.insert(.leftThumbstick) }
        if gamepad.rightThumbstickButton != nil { buttons.insert(.rightThumbstick) }
        if profile.buttons[GCInputXboxPaddleOne] != nil { buttons.insert(.paddle1) }
        if profile.buttons[GCInputXboxPaddleTwo] != nil { buttons.insert(.paddle2) }
        if profile.buttons[GCInputXboxPaddleThree] != nil { buttons.insert(.paddle3) }
        if profile.buttons[GCInputXboxPaddleFour] != nil { buttons.insert(.paddle4) }
        if profile.buttons[GCInputButtonShare] != nil { buttons.insert(.miscellaneous) }
        if profile.buttons[GCInputDualShockTouchpadButton] != nil {
            buttons.insert(.touchpadClick)
        }

        var capabilities: ControllerCapabilities = [.analogTriggers]
        if record.feedback.supportsRumble { capabilities.insert(.rumble) }
        if record.feedback.supportsTriggerRumble { capabilities.insert(.triggerRumble) }
        if profile.dpads[GCInputDualShockTouchpadOne] != nil || !record.touchpads.isEmpty {
            capabilities.insert(.touchpad)
        }
        if record.touchpads.count > 1 { capabilities.insert(.secondTouchpad) }
        // Both sensors are asked for separately. A pad can report rotation and
        // not acceleration, and claiming a sensor the pad does not have is not
        // a cosmetic error: the capability bits are what the host reads to pick
        // which controller it emulates, so a false accelerometer bit changes the
        // emulated device and therefore which driver stack claims it on Windows.
        if let motion = controller.motion {
            if motion.hasGravityAndUserAcceleration { capabilities.insert(.accelerometer) }
            if motion.hasRotationRate { capabilities.insert(.gyroscope) }
        }
        if controller.battery != nil { capabilities.insert(.battery) }
        if controller.light != nil { capabilities.insert(.rgbLED) }

        return ControllerIdentity(type: controllerType(controller, gamepad: gamepad),
                                  supportedButtons: buttons,
                                  capabilities: capabilities)
    }

    private func controllerType(_ controller: GCController,
                                gamepad: GCExtendedGamepad) -> MoonlightControllerType {
        if gamepad is GCDualShockGamepad || gamepad is GCDualSenseGamepad {
            return .playStation
        }
        if gamepad is GCXboxGamepad { return .xbox }
        let description = "\(controller.productCategory) \(controller.vendorName ?? "")".lowercased()
        if description.contains("nintendo") || description.contains("switch") {
            return .nintendo
        }
        return .unknown
    }

    private func batteryState(_ controller: GCController) -> ControllerBatteryState? {
        guard let battery = controller.battery else { return nil }
        let status: ControllerBatteryStatus
        switch battery.batteryState {
        case .discharging:
            status = .discharging
        case .charging:
            status = .charging
        case .full:
            status = .full
        case .unknown:
            status = .unknown
        @unknown default:
            status = .unknown
        }
        return ControllerBatteryState(status: status, level: battery.batteryLevel)
    }

    private func uniqueTouchpads(_ profile: GCPhysicalInputProfile) -> [GCControllerTouchpad] {
        var result: [GCControllerTouchpad] = []
        for (_, touchpad) in profile.touchpads.sorted(by: { $0.key < $1.key }) {
            if !result.contains(where: { $0 === touchpad }) {
                result.append(touchpad)
                if result.count == 2 { break }
            }
        }
        return result
    }

    private func set(_ buttons: inout ControllerButtons,
                     _ button: ControllerButtons,
                     _ pressed: Bool) {
        if pressed { buttons.insert(button) }
    }
}

// MARK: - Prepared feedback

/// One motor's CoreHaptics player, with its dynamic parameter and parameter
/// array allocated when the controller connects. Host callbacks mutate the
/// prepared parameter, submit it, and start or stop the player.
///
/// This is SDL's method: a plain player whose one continuous event lasts
/// `GCHapticDurationInfinite`, started when the host asks for any strength and
/// stopped at zero. It can't be an advanced looping player. On a GameController
/// haptics engine `makeAdvancedPlayer` throws `NSXPCConnectionInterrupted`
/// (4097), and `playsHapticsOnly` leaves the engine not running (-4805), both
/// measured with an Xbox Series pad over Bluetooth. Either one means no motor
/// is ever prepared and the pad is reported without rumble.
private final class PreparedHapticMotor {
    private let engine: CHHapticEngine
    private let pattern: CHHapticPattern
    private var player: any CHHapticPatternPlayer
    private let intensity: CHHapticDynamicParameter
    private let parameters: [CHHapticDynamicParameter]
    private var playing = false

    init?(haptics: GCDeviceHaptics, locality: GCHapticsLocality, sharpness: Float) {
        guard let engine = haptics.createEngine(withLocality: locality) else {
            ServalLog.failure(.controllerHapticsUnavailable,
                              "\(locality.rawValue): createEngine returned nil")
            return nil
        }
        var step = "pattern"
        do {
            engine.isAutoShutdownEnabled = false
            let event = CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
                ],
                relativeTime: 0,
                duration: TimeInterval(GCHapticDurationInfinite))
            let pattern = try CHHapticPattern(events: [event], parameters: [])
            step = "engine.start"
            try engine.start()
            step = "makePlayer"
            let player = try engine.makePlayer(with: pattern)
            let intensity = CHHapticDynamicParameter(
                parameterID: .hapticIntensityControl,
                value: 0,
                relativeTime: 0)
            self.engine = engine
            self.pattern = pattern
            self.player = player
            self.intensity = intensity
            self.parameters = [intensity]
        } catch {
            let error = error as NSError
            ServalLog.failure(.controllerHapticsUnavailable,
                              "\(locality.rawValue): \(step) failed, \(error.domain) \(error.code)")
            engine.stop(completionHandler: nil)
            return nil
        }
    }

    func setAmplitude(_ amplitude: Float) {
        let amplitude = min(max(amplitude, 0), 1)
        guard amplitude > 0 else {
            if playing {
                try? player.stop(atTime: CHHapticTimeImmediate)
                playing = false
            }
            return
        }
        intensity.value = amplitude
        do {
            try play()
        } catch {
            // A haptics server reset stops the engine and invalidates its
            // players. Restart it and rebuild the player once; if that fails
            // too, this update is dropped and the next one tries again.
            playing = false
            guard (try? engine.start()) != nil,
                  let rebuilt = try? engine.makePlayer(with: pattern) else { return }
            player = rebuilt
            try? play()
        }
    }

    func stop() {
        if playing {
            try? player.stop(atTime: CHHapticTimeImmediate)
            playing = false
        }
        engine.stop(completionHandler: nil)
    }

    /// Sends the strength before starting, the order SDL uses, so a player
    /// that was stopped comes back at the new strength rather than the last.
    private func play() throws {
        try player.sendParameters(parameters, atTime: CHHapticTimeImmediate)
        if !playing {
            try player.start(atTime: CHHapticTimeImmediate)
            playing = true
        }
    }
}

private final class PreparedControllerFeedback {
    private let lowFrequency: PreparedHapticMotor?
    private let highFrequency: PreparedHapticMotor?
    private let handleFallback: PreparedHapticMotor?
    private let leftTrigger: PreparedHapticMotor?
    private let rightTrigger: PreparedHapticMotor?
    private let triggerFallback: PreparedHapticMotor?

    var supportsRumble: Bool {
        lowFrequency != nil || highFrequency != nil || handleFallback != nil
    }

    var supportsTriggerRumble: Bool {
        leftTrigger != nil || rightTrigger != nil || triggerFallback != nil
    }

    init(controller: GCController) {
        guard let haptics = controller.haptics else {
            lowFrequency = nil
            highFrequency = nil
            handleFallback = nil
            leftTrigger = nil
            rightTrigger = nil
            triggerFallback = nil
            return
        }
        let localities = haptics.supportedLocalities

        if localities.contains(.leftHandle) {
            lowFrequency = PreparedHapticMotor(haptics: haptics,
                                               locality: .leftHandle,
                                               sharpness: 0)
        } else {
            lowFrequency = nil
        }
        if localities.contains(.rightHandle) {
            highFrequency = PreparedHapticMotor(haptics: haptics,
                                                locality: .rightHandle,
                                                sharpness: 1)
        } else {
            highFrequency = nil
        }
        if lowFrequency == nil, highFrequency == nil {
            let locality: GCHapticsLocality = localities.contains(.handles)
                ? .handles
                : .default
            handleFallback = PreparedHapticMotor(haptics: haptics,
                                                 locality: locality,
                                                 sharpness: 0.5)
        } else {
            handleFallback = nil
        }

        if localities.contains(.leftTrigger) {
            leftTrigger = PreparedHapticMotor(haptics: haptics,
                                              locality: .leftTrigger,
                                              sharpness: 0.5)
        } else {
            leftTrigger = nil
        }
        if localities.contains(.rightTrigger) {
            rightTrigger = PreparedHapticMotor(haptics: haptics,
                                               locality: .rightTrigger,
                                               sharpness: 0.5)
        } else {
            rightTrigger = nil
        }
        if leftTrigger == nil,
           rightTrigger == nil,
           localities.contains(.triggers) {
            triggerFallback = PreparedHapticMotor(haptics: haptics,
                                                  locality: .triggers,
                                                  sharpness: 0.5)
        } else {
            triggerFallback = nil
        }
    }

    func rumble(lowFrequency low: UInt16, highFrequency high: UInt16) {
        let lowAmplitude = Float(low) / Float(UInt16.max)
        let highAmplitude = Float(high) / Float(UInt16.max)
        lowFrequency?.setAmplitude(lowAmplitude)
        highFrequency?.setAmplitude(highAmplitude)
        handleFallback?.setAmplitude(max(lowAmplitude, highAmplitude))
    }

    func rumbleTriggers(left: UInt16, right: UInt16) {
        let leftAmplitude = Float(left) / Float(UInt16.max)
        let rightAmplitude = Float(right) / Float(UInt16.max)
        leftTrigger?.setAmplitude(leftAmplitude)
        rightTrigger?.setAmplitude(rightAmplitude)
        triggerFallback?.setAmplitude(max(leftAmplitude, rightAmplitude))
    }

    func stop() {
        lowFrequency?.stop()
        highFrequency?.stop()
        handleFallback?.stop()
        leftTrigger?.stop()
        rightTrigger?.stop()
        triggerFallback?.stop()
    }
}

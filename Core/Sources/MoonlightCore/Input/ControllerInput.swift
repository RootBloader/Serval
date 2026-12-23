import CMoonlight
import Foundation
import Synchronization

// MARK: - Protocol values

/// Buttons in moonlight-common-c's controller bitfield.
public struct ControllerButtons: OptionSet, Sendable, Equatable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let dpadUp = Self(rawValue: 0x000001)
    public static let dpadDown = Self(rawValue: 0x000002)
    public static let dpadLeft = Self(rawValue: 0x000004)
    public static let dpadRight = Self(rawValue: 0x000008)
    public static let menu = Self(rawValue: 0x000010)
    public static let options = Self(rawValue: 0x000020)
    public static let leftThumbstick = Self(rawValue: 0x000040)
    public static let rightThumbstick = Self(rawValue: 0x000080)
    public static let leftShoulder = Self(rawValue: 0x000100)
    public static let rightShoulder = Self(rawValue: 0x000200)
    public static let home = Self(rawValue: 0x000400)
    public static let a = Self(rawValue: 0x001000)
    public static let b = Self(rawValue: 0x002000)
    public static let x = Self(rawValue: 0x004000)
    public static let y = Self(rawValue: 0x008000)
    public static let paddle1 = Self(rawValue: 0x010000)
    public static let paddle2 = Self(rawValue: 0x020000)
    public static let paddle3 = Self(rawValue: 0x040000)
    public static let paddle4 = Self(rawValue: 0x080000)
    public static let touchpadClick = Self(rawValue: 0x100000)
    public static let miscellaneous = Self(rawValue: 0x200000)
}

/// Device-independent controller state. Analog values use GameController's
/// normalized ranges and are clamped only when encoded for the wire.
public struct ControllerInputState: Sendable, Equatable {
    public var buttons: ControllerButtons
    public var leftTrigger: Float
    public var rightTrigger: Float
    public var leftStickX: Float
    public var leftStickY: Float
    public var rightStickX: Float
    public var rightStickY: Float

    public init(buttons: ControllerButtons = [],
                leftTrigger: Float = 0,
                rightTrigger: Float = 0,
                leftStickX: Float = 0,
                leftStickY: Float = 0,
                rightStickX: Float = 0,
                rightStickY: Float = 0) {
        self.buttons = buttons
        self.leftTrigger = leftTrigger
        self.rightTrigger = rightTrigger
        self.leftStickX = leftStickX
        self.leftStickY = leftStickY
        self.rightStickX = rightStickX
        self.rightStickY = rightStickY
    }

    public static let zero = Self()

    public var wireState: ControllerWireState {
        ControllerWireState(
            buttonFlags: buttons.rawValue,
            leftTrigger: Self.encodeTrigger(leftTrigger),
            rightTrigger: Self.encodeTrigger(rightTrigger),
            leftStickX: Self.encodeStick(leftStickX),
            // GameController and Moonlight both use positive Y for stick-up.
            leftStickY: Self.encodeStick(leftStickY),
            rightStickX: Self.encodeStick(rightStickX),
            rightStickY: Self.encodeStick(rightStickY))
    }

    private static func encodeTrigger(_ value: Float) -> UInt8 {
        guard value.isFinite else { return 0 }
        let clamped = min(max(value, 0), 1)
        return UInt8(clamped * 255)
    }

    private static func encodeStick(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        if value <= -1 { return .min }
        if value >= 1 { return .max }
        return Int16(value * Float(Int16.max))
    }
}

/// The fixed-width representation passed to `LiSendMultiControllerEvent`.
public struct ControllerWireState: Sendable, Equatable {
    public var buttonFlags: UInt32
    public var leftTrigger: UInt8
    public var rightTrigger: UInt8
    public var leftStickX: Int16
    public var leftStickY: Int16
    public var rightStickX: Int16
    public var rightStickY: Int16
}

public enum MoonlightControllerType: UInt8, Sendable {
    case unknown = 0
    case xbox = 1
    case playStation = 2
    case nintendo = 3
}

public struct ControllerCapabilities: OptionSet, Sendable, Equatable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let analogTriggers = Self(rawValue: 0x001)
    public static let rumble = Self(rawValue: 0x002)
    public static let triggerRumble = Self(rawValue: 0x004)
    public static let touchpad = Self(rawValue: 0x008)
    public static let accelerometer = Self(rawValue: 0x010)
    public static let gyroscope = Self(rawValue: 0x020)
    public static let battery = Self(rawValue: 0x040)
    public static let rgbLED = Self(rawValue: 0x080)
    public static let secondTouchpad = Self(rawValue: 0x100)
}

public struct ControllerIdentity: Sendable, Equatable {
    public var type: MoonlightControllerType
    public var supportedButtons: ControllerButtons
    public var capabilities: ControllerCapabilities

    public init(type: MoonlightControllerType,
                supportedButtons: ControllerButtons,
                capabilities: ControllerCapabilities) {
        self.type = type
        self.supportedButtons = supportedButtons
        self.capabilities = capabilities
    }
}

public enum ControllerBatteryStatus: UInt8, Sendable {
    case unknown = 0
    case notPresent = 1
    case discharging = 2
    case charging = 3
    case notCharging = 4
    case full = 5
}

public struct ControllerBatteryState: Sendable, Equatable {
    public var status: ControllerBatteryStatus
    /// A normalized value, or nil when GameController has no useful reading.
    public var level: Float?

    public init(status: ControllerBatteryStatus, level: Float?) {
        self.status = status
        self.level = level
    }

    public var percentage: UInt8 {
        guard let level, level.isFinite else {
            return UInt8(LI_BATTERY_PERCENTAGE_UNKNOWN)
        }
        let clamped = min(max(level, 0), 1)
        return UInt8((clamped * 100).rounded())
    }
}

// MARK: - Motion and touch

public enum ControllerMotionType: UInt8, Sendable {
    case accelerometer = 1
    case gyroscope = 2
}

/// One value read from GameController, before Moonlight unit conversion.
public struct ControllerMotionSample: Sendable, Equatable {
    public var type: ControllerMotionType
    public var x: Double
    public var y: Double
    public var z: Double
    public var timestampNanoseconds: UInt64

    public init(type: ControllerMotionType,
                x: Double,
                y: Double,
                z: Double,
                timestampNanoseconds: UInt64) {
        self.type = type
        self.x = x
        self.y = y
        self.z = z
        self.timestampNanoseconds = timestampNanoseconds
    }

    public var moonlightValue: ControllerMotionValue {
        let scale: Double
        switch type {
        case .accelerometer:
            // GameController reports multiples of g. Moonlight follows SDL
            // and requires SI acceleration, inclusive of gravity.
            scale = 9.80665
        case .gyroscope:
            // GameController reports rad/s while Moonlight requires deg/s.
            scale = 180 / .pi
        }

        // Both APIs use x right, y up, and z toward the player for a
        // controller held normally. Their positive rotations also follow the
        // same right-hand/counter-clockwise convention, so no axis is negated.
        return ControllerMotionValue(type: type,
                                     x: Float(x * scale),
                                     y: Float(y * scale),
                                     z: Float(z * scale))
    }
}

public struct ControllerMotionValue: Sendable, Equatable {
    public var type: ControllerMotionType
    public var x: Float
    public var y: Float
    public var z: Float
}

public enum ControllerTouchPhase: UInt8, Sendable {
    case down = 1
    case up = 2
    case move = 3
    case cancel = 4
}

/// A source-level contact. `contactIndex` distinguishes two fingers on one
/// surface; `touchpadIndex` distinguishes separate physical touchpads.
public struct ControllerTouchContact: Sendable, Equatable {
    public var phase: ControllerTouchPhase
    public var touchpadIndex: UInt8
    public var contactIndex: UInt8
    public var x: Float
    public var y: Float
    public var pressure: Float

    public init(phase: ControllerTouchPhase,
                touchpadIndex: UInt8,
                contactIndex: UInt8,
                x: Float,
                y: Float,
                pressure: Float = 1) {
        self.phase = phase
        self.touchpadIndex = touchpadIndex
        self.contactIndex = contactIndex
        self.x = min(max(x.isFinite ? x : 0, 0), 1)
        self.y = min(max(y.isFinite ? y : 0, 0), 1)
        self.pressure = min(max(pressure.isFinite ? pressure : 0, 0), 1)
    }

    /// Converts GameController's -1...1, Y-up touch axes to Moonlight's
    /// normalized top-left origin.
    public static func gameController(phase: ControllerTouchPhase,
                                      touchpadIndex: UInt8,
                                      contactIndex: UInt8,
                                      x: Float,
                                      y: Float,
                                      pressure: Float = 1) -> Self {
        Self(phase: phase,
             touchpadIndex: touchpadIndex,
             contactIndex: contactIndex,
             x: (1 + x) * 0.5,
             y: 1 - (1 + y) * 0.5,
             pressure: pressure)
    }
}

// MARK: - Stable player slots

public struct ControllerDeviceID: RawRepresentable, Sendable, Hashable {
    public var rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

public struct ControllerSlotTransition: Sendable, Equatable {
    public var slot: UInt8
    public var activeMask: UInt16
}

/// Assigns the lowest free slot without ever renumbering a live controller.
public struct ControllerSlotStateMachine: Sendable {
    /// Sixteen, the width of the protocol's `activeGamepadMask`.
    public static let capacity = 16

    private var slots: [ControllerDeviceID?] = Array(repeating: nil, count: ControllerSlotStateMachine.capacity)

    /// The slot freed most recently, held back from the next allocation.
    ///
    /// A departure is an empty state packet with the slot's bit cleared, and an
    /// arrival for the same slot is another empty packet with it set again. The
    /// protocol library batches queued controller packets by comparing button
    /// flags alone, and it stopped comparing the mask in late 2025, so two empty
    /// packets for one slot inside a single send tick collapse into one carrying
    /// only the final mask. The host then never observes the departure, still
    /// believes it owns that slot, and refuses the arrival as already allocated,
    /// which leaves the reconnected pad dead until the session ends.
    ///
    /// Handing the next pad a different slot sidesteps the collision entirely.
    /// The cost is that a slot number can climb across repeated reconnects; the
    /// held-back slot is released as soon as any other allocation happens, and a
    /// full table falls back to reuse, so the drift is bounded and temporary.
    private var recentlyFreed: UInt8?

    public init() {}

    public var activeMask: UInt16 {
        slots.enumerated().reduce(into: UInt16(0)) { mask, entry in
            if entry.element != nil {
                mask |= UInt16(1) << UInt16(entry.offset)
            }
        }
    }

    public var activeCount: Int {
        slots.reduce(into: 0) { $0 += $1 == nil ? 0 : 1 }
    }

    public mutating func connect(_ id: ControllerDeviceID) -> ControllerSlotTransition? {
        if let existing = slot(for: id) {
            return ControllerSlotTransition(slot: existing, activeMask: activeMask)
        }
        // Lowest free slot, skipping the one just vacated. Falling back to it
        // when nothing else is free keeps a full table working.
        let free = slots.indices.filter { slots[$0] == nil }
        guard let index = free.first(where: { UInt8($0) != recentlyFreed }) ?? free.first else {
            return nil
        }
        slots[index] = id
        recentlyFreed = nil
        return ControllerSlotTransition(slot: UInt8(index), activeMask: activeMask)
    }

    public func update(_ id: ControllerDeviceID) -> ControllerSlotTransition? {
        guard let slot = slot(for: id) else { return nil }
        return ControllerSlotTransition(slot: slot, activeMask: activeMask)
    }

    public mutating func disconnect(_ id: ControllerDeviceID) -> ControllerSlotTransition? {
        guard let index = slots.firstIndex(where: { $0 == id }) else { return nil }
        slots[index] = nil
        recentlyFreed = UInt8(index)
        return ControllerSlotTransition(slot: UInt8(index), activeMask: activeMask)
    }

    public func device(in slot: UInt8) -> ControllerDeviceID? {
        guard Int(slot) < slots.count else { return nil }
        return slots[Int(slot)]
    }

    public func slot(for id: ControllerDeviceID) -> UInt8? {
        slots.firstIndex(where: { $0 == id }).map(UInt8.init)
    }
}

// MARK: - Protocol sink

/// The five controller calls exposed by moonlight-common-c.
public protocol ControllerEventSink: Sendable {
    func sendControllerArrival(slot: UInt8,
                               activeMask: UInt16,
                               identity: ControllerIdentity)
    func sendControllerState(slot: UInt8,
                             activeMask: UInt16,
                             state: ControllerInputState)
    func sendControllerBattery(slot: UInt8, battery: ControllerBatteryState)
    func sendControllerMotion(slot: UInt8, value: ControllerMotionValue)
    func sendControllerTouch(slot: UInt8,
                             phase: ControllerTouchPhase,
                             touchpadIndex: UInt8,
                             pointerID: UInt32,
                             x: Float,
                             y: Float,
                             pressure: Float)
}

public struct MoonlightControllerEventSink: ControllerEventSink {
    public init() {}

    public func sendControllerArrival(slot: UInt8,
                                      activeMask: UInt16,
                                      identity: ControllerIdentity) {
        _ = LiSendControllerArrivalEvent(slot,
                                         activeMask,
                                         identity.type.rawValue,
                                         identity.supportedButtons.rawValue,
                                         identity.capabilities.rawValue)
    }

    public func sendControllerState(slot: UInt8,
                                    activeMask: UInt16,
                                    state: ControllerInputState) {
        let wire = state.wireState
        _ = LiSendMultiControllerEvent(
            Int16(slot),
            Int16(bitPattern: activeMask),
            Int32(bitPattern: wire.buttonFlags),
            wire.leftTrigger,
            wire.rightTrigger,
            wire.leftStickX,
            wire.leftStickY,
            wire.rightStickX,
            wire.rightStickY)
    }

    public func sendControllerBattery(slot: UInt8, battery: ControllerBatteryState) {
        _ = LiSendControllerBatteryEvent(slot, battery.status.rawValue, battery.percentage)
    }

    public func sendControllerMotion(slot: UInt8, value: ControllerMotionValue) {
        _ = LiSendControllerMotionEvent(slot, value.type.rawValue, value.x, value.y, value.z)
    }

    public func sendControllerTouch(slot: UInt8,
                                    phase: ControllerTouchPhase,
                                    touchpadIndex: UInt8,
                                    pointerID: UInt32,
                                    x: Float,
                                    y: Float,
                                    pressure: Float) {
        _ = LiSendControllerTouchEvent2(slot,
                                        phase.rawValue,
                                        touchpadIndex,
                                        pointerID,
                                        x,
                                        y,
                                        pressure)
    }
}

// MARK: - Source boundary

public struct ControllerDevice: Sendable, Equatable {
    public var id: ControllerDeviceID
    public var identity: ControllerIdentity
    public var state: ControllerInputState
    public var battery: ControllerBatteryState?

    public init(id: ControllerDeviceID,
                identity: ControllerIdentity,
                state: ControllerInputState = .zero,
                battery: ControllerBatteryState? = nil) {
        self.id = id
        self.identity = identity
        self.state = state
        self.battery = battery
    }
}

public struct ControllerSourceHandlers: Sendable {
    public var connected: @Sendable (ControllerDevice) -> Void
    public var disconnected: @Sendable (ControllerDeviceID) -> Void
    public var inputChanged: @Sendable (ControllerDeviceID,
                                        ControllerInputState,
                                        ControllerBatteryState?) -> Void
    public var motionChanged: @Sendable (ControllerDeviceID, ControllerMotionSample) -> Void
    public var touchChanged: @Sendable (ControllerDeviceID, ControllerTouchContact) -> Void

    public init(connected: @escaping @Sendable (ControllerDevice) -> Void,
                disconnected: @escaping @Sendable (ControllerDeviceID) -> Void,
                inputChanged: @escaping @Sendable (ControllerDeviceID,
                                                    ControllerInputState,
                                                    ControllerBatteryState?) -> Void,
                motionChanged: @escaping @Sendable (ControllerDeviceID,
                                                     ControllerMotionSample) -> Void,
                touchChanged: @escaping @Sendable (ControllerDeviceID,
                                                    ControllerTouchContact) -> Void) {
        self.connected = connected
        self.disconnected = disconnected
        self.inputChanged = inputChanged
        self.motionChanged = motionChanged
        self.touchChanged = touchChanged
    }
}

public protocol ControllerSource: Sendable {
    var currentDevices: [ControllerDevice] { get }
    func setHandlers(_ handlers: ControllerSourceHandlers?)
    func setMotionState(deviceID: ControllerDeviceID,
                        type: ControllerMotionType,
                        reportRateHz: UInt16)
    func rumble(deviceID: ControllerDeviceID, lowFrequency: UInt16, highFrequency: UInt16)
    func rumbleTriggers(deviceID: ControllerDeviceID, left: UInt16, right: UInt16)
    func setLED(deviceID: ControllerDeviceID, red: UInt8, green: UInt8, blue: UInt8)
}

// MARK: - Lifecycle owner

public final class ControllerInputManager: Sendable {
    private struct MotionRuntime: Sendable {
        var accelerometerRate: UInt16 = 0
        var gyroscopeRate: UInt16 = 0
        var lastAccelerometerTimestamp: UInt64 = 0
        var lastGyroscopeTimestamp: UInt64 = 0
        var sentAccelerometer = false
        var sentGyroscope = false
    }

    private struct TouchRuntime: Sendable {
        // Two contacts on each of the two protocol touchpads.
        var pointerIDs: [UInt32?] = Array(repeating: nil, count: 4)
    }

    private struct State: Sendable {
        var started = false
        var slots = ControllerSlotStateMachine()
        var batteries: [ControllerBatteryState?] = Array(repeating: nil, count: 16)
        var motion: [MotionRuntime] = Array(repeating: MotionRuntime(), count: 16)
        var touches: [TouchRuntime] = Array(repeating: TouchRuntime(), count: 16)
        var nextPointerID: UInt32 = 1
    }

    private let source: any ControllerSource
    private let sink: any ControllerEventSink
    private let state = Mutex(State())
    /// Serializes source installation/removal without making source callbacks
    /// take the lifecycle lock.
    private let lifecycle = Mutex(())
    /// Keeps arrival, input, touch, and removal packets in callback order even
    /// when GameController invokes handlers on different threads.
    private let eventOrder = Mutex(())

    public init(source: any ControllerSource, sink: any ControllerEventSink) {
        self.source = source
        self.sink = sink
    }

    public func start() {
        lifecycle.withLock { _ in
            let shouldStart = state.withLock { state -> Bool in
                guard !state.started else { return false }
                state.started = true
                return true
            }
            guard shouldStart else { return }

            source.setHandlers(ControllerSourceHandlers(
                connected: { [weak self] in self?.connect($0) },
                disconnected: { [weak self] in self?.disconnect($0) },
                inputChanged: { [weak self] in self?.sendInput(from: $0, state: $1, battery: $2) },
                motionChanged: { [weak self] in self?.sendMotion(from: $0, sample: $1) },
                touchChanged: { [weak self] in self?.sendTouch(from: $0, contact: $1) }))

            // Handlers are installed before the snapshot so a hotplug in this
            // window is either delivered or appears in the snapshot. Duplicate
            // connect delivery is harmless in the slot state machine.
            for device in source.currentDevices {
                connect(device)
            }
        }
    }

    public func stop() {
        lifecycle.withLock { _ in
            let wasStarted = eventOrder.withLock { _ -> Bool in
                // Tell the host every pad has left before the connection ends.
                // There is no removal API in the protocol: a departure is an
                // empty state packet on the slot with its bit cleared from the
                // mask, and nothing else. Dropping the slot table silently would
                // leave the host holding pads that no longer exist, and its own
                // teardown is deferred behind a session reaper it polls, so an
                // explicit removal is the only lever this side has to keep a
                // quick reconnect from colliding with the previous session.
                let (started, farewells) = state.withLock { state -> (Bool, [ControllerSlotTransition]) in
                    guard state.started else { return (false, []) }
                    var farewells: [ControllerSlotTransition] = []
                    for slot in UInt8(0)..<UInt8(ControllerSlotStateMachine.capacity) {
                        guard let device = state.slots.device(in: slot),
                              let transition = state.slots.disconnect(device) else { continue }
                        farewells.append(transition)
                    }
                    state = State()
                    return (true, farewells)
                }
                for farewell in farewells {
                    sink.sendControllerState(slot: farewell.slot,
                                             activeMask: farewell.activeMask,
                                             state: .zero)
                }
                return started
            }
            guard wasStarted else { return }
            source.setHandlers(nil)
        }
    }

    public func connect(_ device: ControllerDevice) {
        eventOrder.withLock { _ in
            let transition = state.withLock { state -> ControllerSlotTransition? in
                guard state.started, state.slots.slot(for: device.id) == nil else { return nil }
                guard let transition = state.slots.connect(device.id) else { return nil }
                state.batteries[Int(transition.slot)] = device.battery
                return transition
            }
            guard let transition else { return }

            // Hosts must learn the controller's capabilities before receiving
            // its first state packet.
            sink.sendControllerArrival(slot: transition.slot,
                                       activeMask: transition.activeMask,
                                       identity: device.identity)
            if let battery = device.battery {
                sink.sendControllerBattery(slot: transition.slot, battery: battery)
            }
            sink.sendControllerState(slot: transition.slot,
                                     activeMask: transition.activeMask,
                                     state: device.state)
        }
    }

    public func sendInput(from deviceID: ControllerDeviceID,
                          state input: ControllerInputState,
                          battery: ControllerBatteryState?) {
        eventOrder.withLock { _ in
            let update = state.withLock {
                state -> (ControllerSlotTransition, ControllerBatteryState?)? in
                guard state.started, let transition = state.slots.update(deviceID) else { return nil }
                let index = Int(transition.slot)
                let changedBattery = battery != state.batteries[index] ? battery : nil
                state.batteries[index] = battery
                return (transition, changedBattery)
            }
            guard let (transition, changedBattery) = update else { return }
            sink.sendControllerState(slot: transition.slot,
                                     activeMask: transition.activeMask,
                                     state: input)
            if let changedBattery {
                sink.sendControllerBattery(slot: transition.slot, battery: changedBattery)
            }
        }
    }

    public func disconnect(_ deviceID: ControllerDeviceID) {
        eventOrder.withLock { _ in
            let transition = state.withLock { state -> ControllerSlotTransition? in
                guard state.started, let transition = state.slots.disconnect(deviceID) else { return nil }
                let index = Int(transition.slot)
                state.batteries[index] = nil
                state.motion[index] = MotionRuntime()
                state.touches[index] = TouchRuntime()
                return transition
            }
            guard let transition else { return }
            sink.sendControllerState(slot: transition.slot,
                                     activeMask: transition.activeMask,
                                     state: .zero)
        }
    }

    public func requestMotion(slot: UInt16,
                              type: ControllerMotionType,
                              reportRateHz: UInt16) {
        let deviceID = state.withLock { state -> ControllerDeviceID? in
            guard state.started, slot < 16,
                  let deviceID = state.slots.device(in: UInt8(slot)) else { return nil }
            let index = Int(slot)
            switch type {
            case .accelerometer:
                state.motion[index].accelerometerRate = reportRateHz
                state.motion[index].sentAccelerometer = false
            case .gyroscope:
                state.motion[index].gyroscopeRate = reportRateHz
                state.motion[index].sentGyroscope = false
            }
            return deviceID
        }
        guard let deviceID else { return }
        source.setMotionState(deviceID: deviceID, type: type, reportRateHz: reportRateHz)
    }

    public func sendMotion(from deviceID: ControllerDeviceID, sample: ControllerMotionSample) {
        eventOrder.withLock { _ in
            let slot = state.withLock { state -> UInt8? in
                guard state.started, let transition = state.slots.update(deviceID) else { return nil }
                let index = Int(transition.slot)
                let rate: UInt16
                let lastTimestamp: UInt64
                let hasSent: Bool
                switch sample.type {
                case .accelerometer:
                    rate = state.motion[index].accelerometerRate
                    lastTimestamp = state.motion[index].lastAccelerometerTimestamp
                    hasSent = state.motion[index].sentAccelerometer
                case .gyroscope:
                    rate = state.motion[index].gyroscopeRate
                    lastTimestamp = state.motion[index].lastGyroscopeTimestamp
                    hasSent = state.motion[index].sentGyroscope
                }
                guard rate > 0 else { return nil }

                let interval = UInt64(1_000_000_000) / UInt64(rate)
                if hasSent,
                   sample.timestampNanoseconds >= lastTimestamp,
                   sample.timestampNanoseconds - lastTimestamp < interval {
                    return nil
                }
                switch sample.type {
                case .accelerometer:
                    state.motion[index].lastAccelerometerTimestamp = sample.timestampNanoseconds
                    state.motion[index].sentAccelerometer = true
                case .gyroscope:
                    state.motion[index].lastGyroscopeTimestamp = sample.timestampNanoseconds
                    state.motion[index].sentGyroscope = true
                }
                return transition.slot
            }
            guard let slot else { return }
            sink.sendControllerMotion(slot: slot, value: sample.moonlightValue)
        }
    }

    public func sendTouch(from deviceID: ControllerDeviceID, contact: ControllerTouchContact) {
        eventOrder.withLock { _ in
            let packet = state.withLock {
                state -> (slot: UInt8, pointerID: UInt32)? in
                guard state.started,
                      contact.touchpadIndex < 2,
                      contact.contactIndex < 2,
                      let transition = state.slots.update(deviceID) else { return nil }
                let index = Int(contact.touchpadIndex) * 2 + Int(contact.contactIndex)
                let slot = Int(transition.slot)
                switch contact.phase {
                case .down:
                    if let existing = state.touches[slot].pointerIDs[index] {
                        return (transition.slot, existing)
                    }
                    let pointerID = state.nextPointerID
                    state.nextPointerID &+= 1
                    if state.nextPointerID == 0 { state.nextPointerID = 1 }
                    state.touches[slot].pointerIDs[index] = pointerID
                    return (transition.slot, pointerID)
                case .move:
                    guard let pointerID = state.touches[slot].pointerIDs[index] else { return nil }
                    return (transition.slot, pointerID)
                case .up, .cancel:
                    guard let pointerID = state.touches[slot].pointerIDs[index] else { return nil }
                    state.touches[slot].pointerIDs[index] = nil
                    return (transition.slot, pointerID)
                }
            }
            guard let packet else { return }
            sink.sendControllerTouch(slot: packet.slot,
                                     phase: contact.phase,
                                     touchpadIndex: contact.touchpadIndex,
                                     pointerID: packet.pointerID,
                                     x: contact.x,
                                     y: contact.y,
                                     pressure: contact.pressure)
        }
    }

    public func rumble(slot: UInt16, lowFrequency: UInt16, highFrequency: UInt16) {
        guard let deviceID = deviceID(for: slot) else { return }
        source.rumble(deviceID: deviceID,
                      lowFrequency: lowFrequency,
                      highFrequency: highFrequency)
    }

    public func rumbleTriggers(slot: UInt16, left: UInt16, right: UInt16) {
        guard let deviceID = deviceID(for: slot) else { return }
        source.rumbleTriggers(deviceID: deviceID, left: left, right: right)
    }

    public func setLED(slot: UInt16, red: UInt8, green: UInt8, blue: UInt8) {
        guard let deviceID = deviceID(for: slot) else { return }
        source.setLED(deviceID: deviceID, red: red, green: green, blue: blue)
    }

    private func deviceID(for slot: UInt16) -> ControllerDeviceID? {
        state.withLock { state in
            guard state.started, slot < 16 else { return nil }
            return state.slots.device(in: UInt8(slot))
        }
    }
}

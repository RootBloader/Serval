import Synchronization
import Testing
@testable import MoonlightCore

private enum RecordedControllerEvent: Sendable, Equatable {
    case arrival(slot: UInt8, mask: UInt16, identity: ControllerIdentity)
    case state(slot: UInt8, mask: UInt16, state: ControllerInputState)
    case battery(slot: UInt8, battery: ControllerBatteryState)
    case motion(slot: UInt8, value: ControllerMotionValue)
    case touch(slot: UInt8,
               phase: ControllerTouchPhase,
               touchpad: UInt8,
               pointerID: UInt32,
               x: Float,
               y: Float,
               pressure: Float)
}

private final class RecordingControllerSink: ControllerEventSink, Sendable {
    let events = Mutex<[RecordedControllerEvent]>([])

    func sendControllerArrival(slot: UInt8,
                               activeMask: UInt16,
                               identity: ControllerIdentity) {
        events.withLock { $0.append(.arrival(slot: slot, mask: activeMask, identity: identity)) }
    }

    func sendControllerState(slot: UInt8,
                             activeMask: UInt16,
                             state: ControllerInputState) {
        events.withLock { $0.append(.state(slot: slot, mask: activeMask, state: state)) }
    }

    func sendControllerBattery(slot: UInt8, battery: ControllerBatteryState) {
        events.withLock { $0.append(.battery(slot: slot, battery: battery)) }
    }

    func sendControllerMotion(slot: UInt8, value: ControllerMotionValue) {
        events.withLock { $0.append(.motion(slot: slot, value: value)) }
    }

    func sendControllerTouch(slot: UInt8,
                             phase: ControllerTouchPhase,
                             touchpadIndex: UInt8,
                             pointerID: UInt32,
                             x: Float,
                             y: Float,
                             pressure: Float) {
        events.withLock {
            $0.append(.touch(slot: slot,
                            phase: phase,
                            touchpad: touchpadIndex,
                            pointerID: pointerID,
                            x: x,
                            y: y,
                            pressure: pressure))
        }
    }
}

private enum FakeFeedback: Sendable, Equatable {
    case motion(ControllerDeviceID, ControllerMotionType, UInt16)
    case rumble(ControllerDeviceID, UInt16, UInt16)
    case triggers(ControllerDeviceID, UInt16, UInt16)
    case led(ControllerDeviceID, UInt8, UInt8, UInt8)
}

private final class FakeControllerSource: ControllerSource, Sendable {
    private struct State {
        var devices: [ControllerDevice]
        var handlers: ControllerSourceHandlers?
        var feedback: [FakeFeedback] = []
        var handlerInstallCount = 0
        var handlerDetachCount = 0
    }

    private let state: Mutex<State>

    init(devices: [ControllerDevice] = []) {
        state = Mutex(State(devices: devices))
    }

    var currentDevices: [ControllerDevice] {
        state.withLock { $0.devices }
    }

    func setHandlers(_ handlers: ControllerSourceHandlers?) {
        state.withLock { state in
            state.handlers = handlers
            if handlers == nil {
                state.handlerDetachCount += 1
            } else {
                state.handlerInstallCount += 1
            }
        }
    }

    func setMotionState(deviceID: ControllerDeviceID,
                        type: ControllerMotionType,
                        reportRateHz: UInt16) {
        state.withLock { $0.feedback.append(.motion(deviceID, type, reportRateHz)) }
    }

    func rumble(deviceID: ControllerDeviceID,
                lowFrequency: UInt16,
                highFrequency: UInt16) {
        state.withLock { $0.feedback.append(.rumble(deviceID, lowFrequency, highFrequency)) }
    }

    func rumbleTriggers(deviceID: ControllerDeviceID, left: UInt16, right: UInt16) {
        state.withLock { $0.feedback.append(.triggers(deviceID, left, right)) }
    }

    func setLED(deviceID: ControllerDeviceID, red: UInt8, green: UInt8, blue: UInt8) {
        state.withLock { $0.feedback.append(.led(deviceID, red, green, blue)) }
    }

    func connect(_ device: ControllerDevice) {
        let handler = state.withLock { state -> (@Sendable (ControllerDevice) -> Void)? in
            state.devices.append(device)
            return state.handlers?.connected
        }
        handler?(device)
    }

    func disconnect(_ id: ControllerDeviceID) {
        let handler = state.withLock { state -> (@Sendable (ControllerDeviceID) -> Void)? in
            state.devices.removeAll { $0.id == id }
            return state.handlers?.disconnected
        }
        handler?(id)
    }

    func changeInput(id: ControllerDeviceID,
                     input: ControllerInputState,
                     battery: ControllerBatteryState? = nil) {
        let handler = state.withLock { $0.handlers?.inputChanged }
        handler?(id, input, battery)
    }

    func changeMotion(id: ControllerDeviceID, sample: ControllerMotionSample) {
        let handler = state.withLock { $0.handlers?.motionChanged }
        handler?(id, sample)
    }

    func changeTouch(id: ControllerDeviceID, contact: ControllerTouchContact) {
        let handler = state.withLock { $0.handlers?.touchChanged }
        handler?(id, contact)
    }

    var feedback: [FakeFeedback] {
        state.withLock { $0.feedback }
    }

    var handlerCounts: (installed: Int, detached: Int) {
        state.withLock { ($0.handlerInstallCount, $0.handlerDetachCount) }
    }
}

private let testIdentity = ControllerIdentity(
    type: .xbox,
    supportedButtons: [.a, .b, .x, .y, .menu],
    capabilities: [.analogTriggers])

private func device(_ value: UInt64,
                    state: ControllerInputState = .zero,
                    battery: ControllerBatteryState? = nil) -> ControllerDevice {
    ControllerDevice(id: ControllerDeviceID(rawValue: value),
                     identity: testIdentity,
                     state: state,
                     battery: battery)
}

@Suite struct ControllerInputTests {
    @Test func everyButtonFlagMatchesMoonlight() {
        let flags: [(ControllerButtons, UInt32)] = [
            (.dpadUp, 0x000001), (.dpadDown, 0x000002),
            (.dpadLeft, 0x000004), (.dpadRight, 0x000008),
            (.menu, 0x000010), (.options, 0x000020),
            (.leftThumbstick, 0x000040), (.rightThumbstick, 0x000080),
            (.leftShoulder, 0x000100), (.rightShoulder, 0x000200),
            (.home, 0x000400),
            (.a, 0x001000), (.b, 0x002000), (.x, 0x004000), (.y, 0x008000),
            (.paddle1, 0x010000), (.paddle2, 0x020000),
            (.paddle3, 0x040000), (.paddle4, 0x080000),
            (.touchpadClick, 0x100000), (.miscellaneous, 0x200000)
        ]
        for (button, rawValue) in flags {
            #expect(button.rawValue == rawValue)
        }
    }

    @Test func sticksEncodeEndpointsCentreSignAndSaturation() {
        #expect(ControllerInputState(leftStickX: -1).wireState.leftStickX == .min)
        #expect(ControllerInputState(leftStickX: 1).wireState.leftStickX == .max)
        #expect(ControllerInputState(leftStickX: 0).wireState.leftStickX == 0)
        #expect(ControllerInputState(leftStickX: -0.5).wireState.leftStickX < 0)
        #expect(ControllerInputState(leftStickX: 0.5).wireState.leftStickX > 0)
        #expect(ControllerInputState(leftStickX: -20).wireState.leftStickX == .min)
        #expect(ControllerInputState(leftStickX: 20).wireState.leftStickX == .max)
        #expect(ControllerInputState(leftStickY: 0.5).wireState.leftStickY > 0)
        #expect(ControllerInputState(rightStickY: -0.5).wireState.rightStickY < 0)
        #expect(ControllerInputState(leftStickX: .nan).wireState.leftStickX == 0)
    }

    @Test func triggersEncodeEndpointsAndSaturation() {
        #expect(ControllerInputState(leftTrigger: 0).wireState.leftTrigger == 0)
        #expect(ControllerInputState(leftTrigger: 1).wireState.leftTrigger == 255)
        #expect(ControllerInputState(leftTrigger: -2).wireState.leftTrigger == 0)
        #expect(ControllerInputState(rightTrigger: 2).wireState.rightTrigger == 255)
        #expect(ControllerInputState(rightTrigger: 0.5).wireState.rightTrigger == 127)
        #expect(ControllerInputState(rightTrigger: .nan).wireState.rightTrigger == 0)
    }

    @Test func firstFourControllersHaveStableSlotsAndFullMasks() {
        var slots = ControllerSlotStateMachine()
        let first = slots.connect(.init(rawValue: 1))
        let second = slots.connect(.init(rawValue: 2))
        let third = slots.connect(.init(rawValue: 3))
        let fourth = slots.connect(.init(rawValue: 4))
        #expect(first == .init(slot: 0, activeMask: 0b0001))
        #expect(second == .init(slot: 1, activeMask: 0b0011))
        #expect(third == .init(slot: 2, activeMask: 0b0111))
        #expect(fourth == .init(slot: 3, activeMask: 0b1111))
        #expect(slots.update(.init(rawValue: 1)) == .init(slot: 0, activeMask: 0b1111))
        #expect(slots.update(.init(rawValue: 3)) == .init(slot: 2, activeMask: 0b1111))
    }

    @Test func aDisconnectedSlotIsNotHandedStraightBackAndLiveControllersKeepTheirNumbers() {
        var slots = ControllerSlotStateMachine()
        _ = slots.connect(.init(rawValue: 1))
        _ = slots.connect(.init(rawValue: 2))
        _ = slots.connect(.init(rawValue: 3))
        let removal = slots.disconnect(.init(rawValue: 2))
        let replacement = slots.connect(.init(rawValue: 4))
        #expect(removal == .init(slot: 1, activeMask: 0b0101))
        // Slot 1 is skipped rather than reused: a departure and an arrival for
        // one slot are both empty packets, and the protocol library batches on
        // button flags alone, so inside a single send tick they merge and the
        // host never sees the slot go away.
        #expect(replacement == .init(slot: 3, activeMask: 0b1101))
        // The pads that never left keep the numbers they already had.
        #expect(slots.update(.init(rawValue: 1))?.slot == 0)
        #expect(slots.update(.init(rawValue: 3))?.slot == 2)
    }

    @Test func aHeldBackSlotIsReleasedOnceAnotherAllocationHasHappened() {
        var slots = ControllerSlotStateMachine()
        _ = slots.connect(.init(rawValue: 1))
        _ = slots.connect(.init(rawValue: 2))
        _ = slots.disconnect(.init(rawValue: 1))
        // Slot 0 is held back, so this lands elsewhere.
        #expect(slots.connect(.init(rawValue: 3))?.slot == 2)
        // The hold is spent, so slot 0 is available again to the next arrival.
        #expect(slots.connect(.init(rawValue: 4))?.slot == 0)
    }

    @Test func aFullTableStillReusesTheSlotThatJustOpened() {
        var slots = ControllerSlotStateMachine()
        for index in 0..<16 { _ = slots.connect(.init(rawValue: UInt64(index))) }
        _ = slots.disconnect(.init(rawValue: 7))
        // Nothing else is free, so avoiding reuse would mean refusing the pad.
        #expect(slots.connect(.init(rawValue: 99))?.slot == 7)
        #expect(slots.activeMask == 0xFFFF)
    }

    @Test func sixteenControllersAreAcceptedAndTheSeventeenthIsIgnored() {
        var slots = ControllerSlotStateMachine()
        for index in 0..<16 {
            let transition = slots.connect(.init(rawValue: UInt64(index)))
            #expect(transition?.slot == UInt8(index))
        }
        #expect(slots.activeMask == 0xFFFF)
        #expect(slots.activeCount == 16)
        let overflow = slots.connect(.init(rawValue: 17))
        #expect(overflow == nil)
    }

    @Test func arrivalPrecedesTheFirstStatePacket() {
        let source = FakeControllerSource(devices: [device(1)])
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        defer { manager.stop() }

        let events = sink.events.withLock { $0 }
        #expect(events.count == 2)
        guard case .arrival(slot: 0, mask: 1, identity: testIdentity) = events[0] else {
            Issue.record("expected arrival first, got \(events)")
            return
        }
        #expect(events[1] == .state(slot: 0, mask: 1, state: .zero))
    }

    @Test func ordinaryEventsRetainTheirControllerAndTheFullActiveMask() {
        let source = FakeControllerSource(devices: [device(1), device(2)])
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        defer { manager.stop() }
        sink.events.withLock { $0.removeAll() }

        let input = ControllerInputState(buttons: [.a], leftStickX: 0.25)
        source.changeInput(id: .init(rawValue: 1), input: input)
        #expect(sink.events.withLock { $0 } == [
            .state(slot: 0, mask: 0b11, state: input)
        ])
    }

    @Test func removalSendsAnEmptyStateWithTheActiveBitCleared() {
        let source = FakeControllerSource(devices: [device(1), device(2)])
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        defer { manager.stop() }
        sink.events.withLock { $0.removeAll() }

        source.disconnect(.init(rawValue: 1))
        #expect(sink.events.withLock { $0 } == [
            .state(slot: 0, mask: 0b10, state: .zero)
        ])
    }

    @Test func staleFeedbackForADisconnectedSlotDoesNothing() {
        let source = FakeControllerSource(devices: [device(1)])
        let manager = ControllerInputManager(source: source, sink: RecordingControllerSink())
        manager.start()
        defer { manager.stop() }
        source.disconnect(.init(rawValue: 1))

        manager.rumble(slot: 0, lowFrequency: 10, highFrequency: 20)
        manager.rumbleTriggers(slot: 0, left: 30, right: 40)
        manager.setLED(slot: 0, red: 1, green: 2, blue: 3)
        manager.requestMotion(slot: 0, type: .gyroscope, reportRateHz: 60)
        #expect(source.feedback.isEmpty)
    }

    @Test func hostFeedbackRoutesToThePhysicalDeviceInTheStableSlot() {
        let source = FakeControllerSource(devices: [device(10), device(20)])
        let manager = ControllerInputManager(source: source, sink: RecordingControllerSink())
        manager.start()
        defer { manager.stop() }

        manager.rumble(slot: 1, lowFrequency: 10, highFrequency: 20)
        manager.rumbleTriggers(slot: 1, left: 30, right: 40)
        manager.setLED(slot: 1, red: 1, green: 2, blue: 3)
        #expect(source.feedback == [
            .rumble(.init(rawValue: 20), 10, 20),
            .triggers(.init(rawValue: 20), 30, 40),
            .led(.init(rawValue: 20), 1, 2, 3)
        ])
    }

    @Test func batteryStateAndPercentageMapping() {
        #expect(ControllerBatteryStatus.unknown.rawValue == 0)
        #expect(ControllerBatteryStatus.notPresent.rawValue == 1)
        #expect(ControllerBatteryStatus.discharging.rawValue == 2)
        #expect(ControllerBatteryStatus.charging.rawValue == 3)
        #expect(ControllerBatteryStatus.notCharging.rawValue == 4)
        #expect(ControllerBatteryStatus.full.rawValue == 5)
        #expect(ControllerBatteryState(status: .unknown, level: nil).percentage == 0xFF)
        #expect(ControllerBatteryState(status: .discharging, level: 0).percentage == 0)
        #expect(ControllerBatteryState(status: .charging, level: 0.42).percentage == 42)
        #expect(ControllerBatteryState(status: .full, level: 1).percentage == 100)
        #expect(ControllerBatteryState(status: .full, level: 2).percentage == 100)
        #expect(ControllerBatteryState(status: .discharging, level: -1).percentage == 0)
    }

    @Test func motionUnitsAndAxesAreConvertedForSDL() {
        let acceleration = ControllerMotionSample(
            type: .accelerometer,
            x: 1,
            y: -2,
            z: 0.5,
            timestampNanoseconds: 0).moonlightValue
        #expect(abs(acceleration.x - 9.80665) < 0.0001)
        #expect(abs(acceleration.y - -19.6133) < 0.0001)
        #expect(abs(acceleration.z - 4.903325) < 0.0001)

        let gyroscope = ControllerMotionSample(
            type: .gyroscope,
            x: .pi,
            y: -.pi / 2,
            z: .pi / 4,
            timestampNanoseconds: 0).moonlightValue
        #expect(abs(gyroscope.x - 180) < 0.0001)
        #expect(abs(gyroscope.y - -90) < 0.0001)
        #expect(abs(gyroscope.z - 45) < 0.0001)
    }

    @Test func motionIsDisabledAtZeroRateAndThrottledAtTheRequestedRate() {
        let source = FakeControllerSource(devices: [device(1)])
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        defer { manager.stop() }
        sink.events.withLock { $0.removeAll() }

        let id = ControllerDeviceID(rawValue: 1)
        source.changeMotion(id: id,
                            sample: .init(type: .gyroscope,
                                          x: 1, y: 2, z: 3,
                                          timestampNanoseconds: 0))
        #expect(sink.events.withLock { $0.isEmpty })

        manager.requestMotion(slot: 0, type: .gyroscope, reportRateHz: 100)
        source.changeMotion(id: id,
                            sample: .init(type: .gyroscope,
                                          x: 1, y: 2, z: 3,
                                          timestampNanoseconds: 1_000_000))
        source.changeMotion(id: id,
                            sample: .init(type: .gyroscope,
                                          x: 2, y: 3, z: 4,
                                          timestampNanoseconds: 5_000_000))
        source.changeMotion(id: id,
                            sample: .init(type: .gyroscope,
                                          x: 3, y: 4, z: 5,
                                          timestampNanoseconds: 11_000_000))
        #expect(sink.events.withLock { $0.count } == 2)

        manager.requestMotion(slot: 0, type: .gyroscope, reportRateHz: 0)
        source.changeMotion(id: id,
                            sample: .init(type: .gyroscope,
                                          x: 4, y: 5, z: 6,
                                          timestampNanoseconds: 30_000_000))
        #expect(sink.events.withLock { $0.count } == 2)
        #expect(source.feedback == [
            .motion(id, .gyroscope, 100),
            .motion(id, .gyroscope, 0)
        ])
    }

    @Test func touchDownMoveAndUpRetainAPointerID() {
        let source = FakeControllerSource(devices: [device(1)])
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        defer { manager.stop() }
        sink.events.withLock { $0.removeAll() }

        let id = ControllerDeviceID(rawValue: 1)
        source.changeTouch(
            id: id,
            contact: .gameController(phase: .down,
                                     touchpadIndex: 0,
                                     contactIndex: 1,
                                     x: -1,
                                     y: 1))
        source.changeTouch(
            id: id,
            contact: .gameController(phase: .move,
                                     touchpadIndex: 0,
                                     contactIndex: 1,
                                     x: 0,
                                     y: 0))
        source.changeTouch(
            id: id,
            contact: .gameController(phase: .up,
                                     touchpadIndex: 0,
                                     contactIndex: 1,
                                     x: 1,
                                     y: -1))

        let events = sink.events.withLock { $0 }
        #expect(events.count == 3)
        guard case .touch(slot: 0, phase: .down, touchpad: 0,
                          pointerID: let downID, x: 0, y: 0, pressure: 1) = events[0],
              case .touch(slot: 0, phase: .move, touchpad: 0,
                          pointerID: let moveID, x: 0.5, y: 0.5, pressure: 1) = events[1],
              case .touch(slot: 0, phase: .up, touchpad: 0,
                          pointerID: let upID, x: 1, y: 1, pressure: 1) = events[2] else {
            Issue.record("unexpected touch events: \(events)")
            return
        }
        #expect(downID == moveID)
        #expect(moveID == upID)
    }

    @Test func fakeSourceCanHotplugAfterStart() {
        let source = FakeControllerSource()
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        defer { manager.stop() }

        source.connect(device(7))
        source.disconnect(.init(rawValue: 7))
        #expect(sink.events.withLock { $0 } == [
            .arrival(slot: 0, mask: 1, identity: testIdentity),
            .state(slot: 0, mask: 1, state: .zero),
            .state(slot: 0, mask: 0, state: .zero)
        ])
    }

    @Test func stoppingTellsTheHostEveryPadHasLeft() {
        let source = FakeControllerSource(devices: [device(1), device(2)])
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        sink.events.withLock { $0.removeAll() }

        manager.stop()

        // One empty packet per occupied slot, each clearing its own bit, ending
        // with an empty mask. Without these the host keeps both slots allocated
        // and refuses the next session's arrivals as already taken.
        #expect(sink.events.withLock { $0 } == [
            .state(slot: 0, mask: 0b10, state: .zero),
            .state(slot: 1, mask: 0b00, state: .zero)
        ])
    }

    @Test func stopDetachesHandlersAndLaterFakeEventsDoNothing() {
        let source = FakeControllerSource(devices: [device(1)])
        let sink = RecordingControllerSink()
        let manager = ControllerInputManager(source: source, sink: sink)
        manager.start()
        manager.stop()
        // Stopping announces the departure of every pad still in the table,
        // because the host is holding those slots and there is no other way to
        // tell it they are gone. The count is taken after that, since what this
        // test is about is that nothing arrives once the handlers are detached.
        let afterStop = sink.events.withLock { $0.count }

        source.connect(device(2))
        source.disconnect(.init(rawValue: 1))
        source.changeInput(id: .init(rawValue: 1), input: .init(buttons: [.a]))
        source.changeMotion(id: .init(rawValue: 1),
                            sample: .init(type: .accelerometer,
                                          x: 1, y: 1, z: 1,
                                          timestampNanoseconds: 1))
        source.changeTouch(id: .init(rawValue: 1),
                           contact: .init(phase: .down,
                                          touchpadIndex: 0,
                                          contactIndex: 0,
                                          x: 0,
                                          y: 0))
        #expect(sink.events.withLock { $0.count } == afterStop)
        #expect(source.handlerCounts.installed == 1)
        #expect(source.handlerCounts.detached == 1)
    }
}

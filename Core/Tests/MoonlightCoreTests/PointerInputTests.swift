import CMoonlight
import Testing
@testable import MoonlightCore

@Suite struct RelativePointerAccumulatorTests {
    @Test(arguments: [
        (0.1, 10.0, Int16(1)),
        (1.0, 10.0, Int16(10)),
        (4.0, 10.0, Int16(40))
    ])
    func sensitivityIsAppliedBeforeTruncation(
        sensitivity: Double, delta: Double, expected: Int16
    ) {
        var accumulator = RelativePointerAccumulator()
        let result = accumulator.consume(deltaX: delta, deltaY: 0,
                                         sensitivity: sensitivity)
        #expect(result == RelativePointerDelta(x: expected, y: 0))
    }

    @Test func sensitivityIsClampedAndInvalidValuesUseOne() {
        #expect(PointerInputConfiguration(sensitivity: 0.01).sensitivity == 0.1)
        #expect(PointerInputConfiguration(sensitivity: 8).sensitivity == 4)
        #expect(PointerInputConfiguration(sensitivity: .nan).sensitivity == 1)
        #expect(PointerInputConfiguration(sensitivity: -.infinity).sensitivity == 1)
    }

    @Test func fractionalMotionAccumulates() {
        var accumulator = RelativePointerAccumulator()
        for _ in 0..<3 {
            #expect(accumulator.consume(
                deltaX: 0.25, deltaY: 0.25, sensitivity: 1
            ) == RelativePointerDelta(x: 0, y: 0))
        }
        #expect(accumulator.consume(
            deltaX: 0.25, deltaY: 0.25, sensitivity: 1
        ) == RelativePointerDelta(x: 1, y: 1))
    }

    @Test func negativeMotionAndHugeValuesDoNotTrap() {
        var accumulator = RelativePointerAccumulator()
        #expect(accumulator.consume(
            deltaX: -1.75, deltaY: -0.25, sensitivity: 1
        ) == RelativePointerDelta(x: -1, y: 0))
        #expect(accumulator.consume(
            deltaX: -0.25, deltaY: -0.75, sensitivity: 1
        ) == RelativePointerDelta(x: -1, y: -1))
        #expect(accumulator.consume(
            deltaX: .greatestFiniteMagnitude,
            deltaY: -.greatestFiniteMagnitude,
            sensitivity: 4
        ) == RelativePointerDelta(x: .max, y: .min))
    }
}

@Suite struct AbsolutePointerTests {
    /// The position goes out on the 32,767-unit plane the host maps onto its
    /// desktop, with AppKit's bottom-left origin turned into the protocol's
    /// top-left one.
    @Test func AppKitOriginBecomesTopLeftOriginOnTheScaledPlane() {
        let sample = PointerPositionSample(
            appKitX: 20, appKitY: 75,
            referenceWidth: 200, referenceHeight: 100)
        #expect(sample == PointerPositionSample(
            normalizedTopLeftX: 0.1, normalizedTopLeftY: 0.25))
        // A tenth of the way across & a quarter of the way down.
        #expect(sample?.x == 3_277)
        #expect(sample?.y == 8_192)
        #expect(sample?.referenceWidth == .max)
        #expect(sample?.referenceHeight == .max)
    }

    /// Whole points against a plane the size of the viewport would move a
    /// 3440-pixel host cursor 2.3 pixels a step from a 1470-point viewport,
    /// & drop the half points a Retina display reports.
    @Test func subPointPositionsReachTheHost() throws {
        func hostPixel(_ appKitX: Double) throws -> Double {
            let sample = try #require(PointerPositionSample(
                appKitX: appKitX, appKitY: 478,
                referenceWidth: 1_470, referenceHeight: 956))
            return Double(sample.x) / Double(sample.referenceWidth) * 3_440
        }
        // Half a point is 1.17 host pixels, & it arrives as that.
        let step = try hostPixel(700.5) - hostPixel(700)
        #expect(abs(step - 3_440.0 / 1_470 / 2) < 0.11)
        // No position lands more than 0.053 of a host pixel from where it was
        // pointed, half the plane's own step of 3440 / 32767.
        for appKitX in stride(from: 0.0, through: 1_470, by: 0.25) {
            let exact = appKitX / 1_470 * 3_440
            #expect(abs(try hostPixel(appKitX) - exact) <= 3_440.0 / 32_767 / 2 + 1e-9)
        }
        // Every half point is its own position. Truncated, 700 & 700.5
        // would be the same one.
        #expect(PointerPositionSample(appKitX: 700, appKitY: 478,
                                      referenceWidth: 1_470, referenceHeight: 956)
            != PointerPositionSample(appKitX: 700.5, appKitY: 478,
                                     referenceWidth: 1_470, referenceHeight: 956))
    }

    @Test func coordinatesAreBoundedByTheReferencePlane() {
        let sample = PointerPositionSample(
            appKitX: 500, appKitY: -20,
            referenceWidth: 200, referenceHeight: 100)
        #expect(sample?.x == .max)
        #expect(sample?.y == .max)
        let origin = PointerPositionSample(
            appKitX: -5, appKitY: 300,
            referenceWidth: 200, referenceHeight: 100)
        #expect(origin?.x == 0)
        #expect(origin?.y == 0)
    }

    @Test func invalidReferenceSizesAreRejected() {
        #expect(PointerPositionSample(
            appKitX: 0, appKitY: 0,
            referenceWidth: 0, referenceHeight: 100) == nil)
        #expect(PointerPositionSample(
            appKitX: 0, appKitY: 0,
            referenceWidth: 100, referenceHeight: -1) == nil)
        #expect(PointerPositionSample(
            appKitX: 0, appKitY: 0,
            referenceWidth: .nan, referenceHeight: 100) == nil)
        #expect(PointerPositionSample(
            appKitX: .infinity, appKitY: 0,
            referenceWidth: 100, referenceHeight: 100) == nil)
        // The viewport's size doesn't go on the wire, so one taller than
        // the protocol's 16-bit plane is only a larger divisor.
        #expect(PointerPositionSample(
            appKitX: 50, appKitY: 16_384,
            referenceWidth: 100, referenceHeight: 32_768)?.y == 16_384)
    }

    @Test func absolutePipelineSendsTheValidatedSample() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(
            configuration: PointerInputConfiguration(pointerMode: .absolute),
            sink: sink)
        let didSend = pipeline.handleAbsolutePosition(
            appKitX: 10, appKitY: 90,
            referenceWidth: 100, referenceHeight: 100)
        #expect(didSend)
        #expect(sink.events == [
            .absolutePosition(PointerPositionSample(
                appKitX: 10, appKitY: 90,
                referenceWidth: 100, referenceHeight: 100)!)
        ])
    }

    @Test func synchronizationUsesAbsoluteInputWithoutChangingRelativeMode() {
        let sink = RecordingPointerEventSink()
        let pipeline = PointerInputPipeline(
            configuration: PointerInputConfiguration(pointerMode: .relative),
            sink: sink)

        #expect(pipeline.synchronizeAbsolutePosition(
            normalizedTopLeftX: 0.25,
            normalizedTopLeftY: 0.75))
        #expect(pipeline.configuration.pointerMode == .relative)
        #expect(sink.events == [
            .absolutePosition(PointerPositionSample(
                normalizedTopLeftX: 0.25,
                normalizedTopLeftY: 0.75)!)
        ])
    }

    @Test func normalizedSynchronizationCoordinatesClampAndRejectInvalidValues() {
        let sample = PointerPositionSample(
            normalizedTopLeftX: -2,
            normalizedTopLeftY: 3)
        #expect(sample?.x == 0)
        #expect(sample?.y == .max)
        #expect(sample?.referenceWidth == .max)
        #expect(sample?.referenceHeight == .max)
        #expect(PointerPositionSample(
            normalizedTopLeftX: .nan,
            normalizedTopLeftY: 0.5) == nil)
    }
}

@Suite struct CursorSynchronizedRelativePointerTests {
    @Test func quarterViewportMotionUsesAQuarterOfTheVirtualCursorPlane() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(
            configuration: PointerInputConfiguration(pointerMode: .relative),
            sink: sink)

        for _ in 0..<4 {
            let sent = pipeline.handleRelativeMotionAsPosition(
                deltaX: 200,
                deltaY: 0,
                viewportWidth: 800,
                viewportHeight: 600)
            #expect(sent)
        }

        #expect(sink.events == [
            .relativeMotionAsPosition(RelativePointerDelta(x: 8_191, y: 0)),
            .relativeMotionAsPosition(RelativePointerDelta(x: 8_192, y: 0)),
            .relativeMotionAsPosition(RelativePointerDelta(x: 8_192, y: 0)),
            .relativeMotionAsPosition(RelativePointerDelta(x: 8_192, y: 0))
        ])
    }

    @Test func viewportSizeChangesTheScaleWithoutLosingFractions() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)

        let sent = pipeline.handleRelativeMotionAsPosition(
            deltaX: 100,
            deltaY: -75,
            viewportWidth: 400,
            viewportHeight: 300)
        #expect(sent)
        #expect(sink.events == [
            .relativeMotionAsPosition(RelativePointerDelta(
                x: 8_191,
                y: -8_191))
        ])
    }

    @Test func invalidViewportKeepsTheOrdinaryPathAvailable() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)

        let sent = pipeline.handleRelativeMotionAsPosition(
            deltaX: 5,
            deltaY: 5,
            viewportWidth: 0,
            viewportHeight: 100)
        #expect(!sent)
        #expect(sink.events.isEmpty)
    }
}

@Suite struct ScrollAccumulatorTests {
    /// macOS scroll acceleration reports a slow notch as a fraction of a line
    /// & a fast one as several, so a wheel event's line delta is the
    /// acceleration curve's, not the hand's. An event that carries no raw
    /// count is one click per moved axis, whole-click calls.
    @Test func aWheelEventWithNoRawCountSendsOneClickPerMovedAxis() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)
        pipeline.handleScroll(horizontal: -2, vertical: 3, precise: false)
        #expect(sink.events == [
            .verticalScroll(1),
            .horizontalScroll(-1)
        ])
    }

    /// A wheel that turned three notches inside one device report says so in
    /// the event's raw delta, which acceleration doesn't scale. One click
    /// for it would drop two notches of every such report.
    @Test func aWheelEventSendsTheNotchesItCarries() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)
        // Accelerated to nine lines down & four across; three notches & two.
        pipeline.handleScroll(horizontal: -4, vertical: 9, precise: false,
                              wheelCountHorizontal: 2, wheelCountVertical: 3)
        #expect(sink.events == [
            .verticalScroll(3),
            .horizontalScroll(-2)
        ])
    }

    /// The direction is the delta's, which has the natural scrolling setting
    /// applied. The raw count's own sign is the device's.
    @Test func theNotchCountTakesItsDirectionFromTheDelta() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.consume(
            horizontal: 0, vertical: -6, precise: false, wheelCountVertical: 2
        ) == ScrollTranslation(vertical: -2, horizontal: 0, precise: false))
        #expect(accumulator.consume(
            horizontal: 0, vertical: 6, precise: false, wheelCountVertical: -2
        ) == ScrollTranslation(vertical: 2, horizontal: 0, precise: false))
        // An axis that didn't scroll sends nothing, whatever its raw count.
        #expect(accumulator.consume(
            horizontal: 0, vertical: 3, precise: false,
            wheelCountHorizontal: 4, wheelCountVertical: 1
        ) == ScrollTranslation(vertical: 1, horizontal: 0, precise: false))
    }

    /// One slow notch arrives as a tenth of a line with a raw count of one,
    /// & is one click. A raw count is also never worth more clicks than the
    /// lines macOS scrolled for the event, so a device whose raw unit is
    /// finer than a notch can't multiply its scrolling.
    @Test func theNotchCountStaysBetweenOneClickAndTheLinesScrolled() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.consume(
            horizontal: 0, vertical: 0.1, precise: false, wheelCountVertical: 1
        ) == ScrollTranslation(vertical: 1, horizontal: 0, precise: false))
        #expect(accumulator.consume(
            horizontal: 0, vertical: 0.1, precise: false, wheelCountVertical: 0.25
        ) == ScrollTranslation(vertical: 1, horizontal: 0, precise: false))
        #expect(accumulator.consume(
            horizontal: 0, vertical: 2, precise: false, wheelCountVertical: 120
        ) == ScrollTranslation(vertical: 2, horizontal: 0, precise: false))
        #expect(accumulator.consume(
            horizontal: 0, vertical: -5_000, precise: false, wheelCountVertical: 900
        ) == ScrollTranslation(vertical: -127, horizontal: 0, precise: false))
        #expect(accumulator.consume(
            horizontal: 0, vertical: 3, precise: false, wheelCountVertical: .nan
        ) == ScrollTranslation(vertical: 1, horizontal: 0, precise: false))
    }

    /// A trackpad's deltas are already the distance. A raw count beside them
    /// changes nothing.
    @Test func preciseInputIgnoresTheWheelCount() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.consume(
            horizontal: -1.5, vertical: 2.25, precise: true,
            wheelCountHorizontal: 7, wheelCountVertical: 7
        ) == ScrollTranslation(vertical: 27, horizontal: -18, precise: true))
    }

    @Test func verticalAndHorizontalPreciseInputUseHighResolutionCalls() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)
        pipeline.handleScroll(horizontal: -1.5, vertical: 2.25, precise: true)
        #expect(sink.events == [
            .verticalHighResolutionScroll(27),
            .horizontalHighResolutionScroll(-18)
        ])
    }

    /// The touch mapping is about what two fingers do, so it may swallow a
    /// trackpad's continuous scroll and send contacts instead. A mouse wheel
    /// has no contacts to send in its place, and swallowing it left anyone on a
    /// real mouse unable to scroll at all.
    @Test func theTouchMappingSwallowsATrackpadButNeverAWheel() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)
        pipeline.configuration = PointerInputConfiguration(gestureMapping: .touch)

        // Trackpad: continuous deltas, reinterpreted as touch contacts.
        pipeline.handleScroll(horizontal: -1.5, vertical: 2.25, precise: true)
        #expect(sink.events.isEmpty)

        // Wheel: one click per moved axis, and the only way a mouse can scroll.
        pipeline.handleScroll(horizontal: -2, vertical: 3, precise: false)
        #expect(sink.events == [
            .verticalScroll(1),
            .horizontalScroll(-1)
        ])
    }

    @Test func momentumKeepsThePhysicalGestureRemainderAndItsOwnTail() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)

        pipeline.handleScroll(horizontal: 0, vertical: 0.04, precise: true,
                              phase: .changed)
        pipeline.handleScroll(horizontal: 0, vertical: 0, precise: true,
                              phase: .ended)
        pipeline.handleScroll(horizontal: 0, vertical: 0.04, precise: true,
                              momentumPhase: .began)
        pipeline.handleScroll(horizontal: 0, vertical: 0.04, precise: true,
                              momentumPhase: .changed)

        #expect(sink.events == [.verticalHighResolutionScroll(1)])
    }

    @Test func finalGestureEndClearsOnlyTheSubUnitRemainders() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)

        pipeline.handleScroll(horizontal: 0.04, vertical: 0.04, precise: true,
                              momentumPhase: .changed)
        pipeline.handleScroll(horizontal: 0, vertical: 0, precise: true,
                              momentumPhase: .ended)
        pipeline.handleScroll(horizontal: 0.04, vertical: 0.04, precise: true,
                              phase: .began)

        #expect(sink.events.isEmpty)
    }

    @Test func naturalScrollSignPassesThroughUnchanged() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)
        pipeline.handleScroll(horizontal: -1, vertical: -1, precise: false)
        #expect(sink.events == [
            .verticalScroll(-1),
            .horizontalScroll(-1)
        ])
    }

    @Test func preciseValuesSaturateWhileAWheelEventStaysOneClick() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.consume(
            horizontal: 1_000, vertical: -1_000, precise: false
        ) == ScrollTranslation(vertical: -1, horizontal: 1, precise: false))
        #expect(accumulator.consume(
            horizontal: .greatestFiniteMagnitude,
            vertical: -.greatestFiniteMagnitude,
            precise: true
        ) == ScrollTranslation(
            vertical: Int16.min, horizontal: Int16.max, precise: true))
    }
}

@Suite struct MagnifyTranslationTests {
    @Test func pinchUsesTheNamedScaleWithItsOriginalSign() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(sink: sink)
        #expect(PointerInputPipeline.pinchToHighResolutionScrollScale == 1_200)

        pipeline.handleMagnify(0.1)
        pipeline.handleMagnify(-0.05)

        #expect(sink.events == [
            .verticalHighResolutionScroll(120),
            .verticalHighResolutionScroll(-60)
        ])
    }

    @Test func disabledGesturesProduceNoPinchScroll() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(
            configuration: PointerInputConfiguration(gestureMapping: .disabled),
            sink: sink)
        pipeline.handleMagnify(1)
        #expect(sink.events.isEmpty)
    }
}

@Suite struct TrackpadTouchTests {
    @Test func touchPhasesAndCancelAllUseProtocolConstants() {
        let sink = RecordingPointerEventSink()
        var pipeline = PointerInputPipeline(
            configuration: PointerInputConfiguration(gestureMapping: .touch),
            sink: sink)

        let samples = [
            TrackpadTouchSample(pointerID: 7, phase: .down,
                                normalizedX: 0.25, normalizedY: 0.75,
                                pressure: 0.5),
            TrackpadTouchSample(pointerID: 7, phase: .move,
                                normalizedX: 0.5, normalizedY: 0.5),
            TrackpadTouchSample(pointerID: 7, phase: .up,
                                normalizedX: 0.75, normalizedY: 0.25),
            TrackpadTouchSample(pointerID: 8, phase: .cancel,
                                normalizedX: 1, normalizedY: 1)
        ]
        #expect(pipeline.handleTrackpadTouches(samples) == .sent)
        #expect(pipeline.cancelAllTrackpadTouches() == .sent)

        let touches = sink.events.compactMap { event -> EncodedTrackpadTouch? in
            guard case .touch(let touch) = event else { return nil }
            return touch
        }
        #expect(touches.map(\.eventType) == [
            UInt8(LI_TOUCH_EVENT_DOWN),
            UInt8(LI_TOUCH_EVENT_MOVE),
            UInt8(LI_TOUCH_EVENT_UP),
            UInt8(LI_TOUCH_EVENT_CANCEL),
            UInt8(LI_TOUCH_EVENT_CANCEL_ALL)
        ])
        #expect(touches.first?.pointerID == 7)
        #expect(touches.first?.pressure == 0.5)
        #expect(touches[1].pressure == 0)
    }

    @Test func touchIDsStayStableThenReleasedIDsAreReused() {
        var allocator = TrackpadTouchIDAllocator<String>()
        let first = allocator.pointerID(for: "finger-a")
        #expect(allocator.pointerID(for: "finger-a") == first)
        let second = allocator.pointerID(for: "finger-b")
        #expect(second != first)
        #expect(allocator.release("finger-a") == first)
        #expect(allocator.pointerID(for: "finger-c") == first)
        #expect(allocator.existingPointerID(for: "finger-b") == second)
    }

    @Test func unsupportedNativeTouchDoesNotSendScrollFallback() {
        let sink = RecordingPointerEventSink(
            touchResult: Int32(LI_ERR_UNSUPPORTED))
        var pipeline = PointerInputPipeline(
            configuration: PointerInputConfiguration(gestureMapping: .touch),
            sink: sink)

        #expect(pipeline.handleTrackpadTouches([
            TrackpadTouchSample(pointerID: 1, phase: .down,
                                normalizedX: 0.5, normalizedY: 0.5)
        ]) == .unsupported)
        pipeline.handleMagnify(0.5)

        #expect(pipeline.lastNativeTouchResult == .unsupported)
        #expect(sink.events.count == 1)
        guard case .touch = sink.events[0] else {
            Issue.record("unsupported touch produced a non-touch fallback")
            return
        }
    }
}

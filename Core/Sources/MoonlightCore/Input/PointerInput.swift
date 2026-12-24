import CMoonlight
import Foundation
import Synchronization

/// How pointer motion reaches the host, and the only thing the Controls tab's
/// two-way picker sets.
///
/// It used to be half of a three-way preset (Desktop, Game, Custom) that moved
/// the trackpad gesture mapping with it. The two were never related: whether
/// two fingers scroll or arrive as host touches has nothing to do with whether
/// the pointer sends deltas or positions, and pairing them meant somebody who
/// wanted absolute pointing also got their scrolling changed, with a Custom
/// mode as the escape hatch. Now the picker sets this and
/// ``TrackpadGestureMapping`` is its own control.
public enum PointerMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Deltas, the way a mouse reports. Right for both things people stream:
    /// games that read the mouse through Raw Input ignore or misread absolute
    /// positions, and the Windows desktop is driven by a mouse like any other
    /// pointing device. With Cursor Sync, a visible desktop may carry those
    /// deltas through Moonlight's virtual absolute cursor to remove host
    /// acceleration; hidden and restricted game cursors still receive the
    /// ordinary relative packet. Nothing about browsing the desktop calls for
    /// the explicit Absolute setting.
    case relative
    /// Positions: the Windows cursor is told where the finger is rather than
    /// how far it moved.
    ///
    /// The exception, not the desktop setting. It is here for the odd
    /// application that mistracks relative motion, and it costs any game that
    /// reads Raw Input, which will misread the positions.
    case absolute

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .relative: "Default"
        case .absolute: "Absolute"
        }
    }

    public var summary: String {
        switch self {
        case .relative: "Best for everyday use and most applications. Relative sends where your mouse is going."
        case .absolute: "Best for workstation use. Absolute sends where your mouse is currently."
        }
    }

    /// The other one, which is what the override chord switches to.
    public var opposite: PointerMode {
        self == .relative ? .absolute : .relative
    }

    /// What the override chord's row is called when this is the mode it
    /// switches to. The picker calls relative "Default", which is the right
    /// word for the mode somebody starts on and the wrong one for a button
    /// that forces it.
    public var forceLabel: String {
        switch self {
        case .relative: "Force relative"
        case .absolute: "Force absolute"
        }
    }
}

/// What two fingers on the trackpad turn into on the host.
///
/// Three-finger gestures stay with macOS whatever this is set to. Mission
/// Control and switching Spaces are how somebody gets out, and a stream that
/// ate them would be a stream with no exits.
public enum TrackpadGestureMapping: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Pan as wheel input, pinch as high-resolution wheel input.
    case scroll
    /// Pan and pinch delivered as native Windows touch contacts.
    case touch
    /// Two fingers send nothing.
    case disabled

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .scroll: "Scrolling"
        case .touch: "Touches on the PC"
        case .disabled: "Nothing"
        }
    }
}

public struct PointerInputConfiguration: Sendable, Equatable {
    public static let sensitivityRange = 0.1 ... 4.0

    public private(set) var sensitivity: Double
    public var pointerMode: PointerMode
    public var gestureMapping: TrackpadGestureMapping

    public init(sensitivity: Double = 1,
                pointerMode: PointerMode = .relative,
                gestureMapping: TrackpadGestureMapping = .scroll) {
        if sensitivity.isFinite, sensitivity > 0 {
            self.sensitivity = min(max(sensitivity, Self.sensitivityRange.lowerBound),
                                   Self.sensitivityRange.upperBound)
        } else {
            self.sensitivity = 1
        }
        self.pointerMode = pointerMode
        self.gestureMapping = gestureMapping
    }
}

public struct RelativePointerDelta: Sendable, Equatable {
    public var x: Int16
    public var y: Int16

    public init(x: Int16, y: Int16) {
        self.x = x
        self.y = y
    }
}

/// Applies sensitivity before retaining fractions for the next sample.
public struct RelativePointerAccumulator: Sendable {
    private var remainderX = 0.0
    private var remainderY = 0.0

    public init() {}

    public mutating func consume(deltaX: Double,
                                 deltaY: Double,
                                 sensitivity: Double) -> RelativePointerDelta {
        RelativePointerDelta(
            x: Self.consumeAxis(deltaX, sensitivity: sensitivity, remainder: &remainderX),
            y: Self.consumeAxis(deltaY, sensitivity: sensitivity, remainder: &remainderY))
    }

    public mutating func reset() {
        remainderX = 0
        remainderY = 0
    }

    private static func consumeAxis(_ delta: Double,
                                    sensitivity: Double,
                                    remainder: inout Double) -> Int16 {
        guard !delta.isNaN else { return 0 }
        let total = remainder + delta * sensitivity
        guard total.isFinite else {
            remainder = 0
            return total.sign == .minus ? .min : .max
        }

        let integral = total.rounded(.towardZero)
        if integral > Double(Int16.max) {
            remainder = 0
            return .max
        }
        if integral < Double(Int16.min) {
            remainder = 0
            return .min
        }
        remainder = total - integral
        return Int16(integral)
    }
}

/// AppKit's phase values reduced to the states needed by the translator.
public enum PointerGesturePhase: String, Codable, Sendable {
    case none
    case began
    case changed
    case ended
    case cancelled
}

public struct ScrollTranslation: Sendable, Equatable {
    /// High-resolution units for precise input, whole clicks otherwise.
    public var vertical: Int16
    /// High-resolution units for precise input, whole clicks otherwise.
    public var horizontal: Int16
    public var precise: Bool

    public init(vertical: Int16, horizontal: Int16, precise: Bool) {
        self.vertical = vertical
        self.horizontal = horizontal
        self.precise = precise
    }
}

/// Converts two-axis scroll input.
///
/// Trackpad input keeps sub-point movement in a remainder so smooth scrolling
/// loses nothing. Wheel input is notch-faithful instead: macOS scroll
/// acceleration turns a slow notch into a fraction of a line and a fast one
/// into several, so accumulating those deltas swallows deliberate single
/// notches & inflates fast spins. Each wheel event becomes one click per
/// notch on each moved axis, leaving the host's own wheel settings in charge.
///
/// The notch count is the event's raw wheel delta
/// (`kCGScrollWheelEventRawDeltaAxis1` & `2`), which acceleration doesn't
/// scale: a wheel that turned three notches inside one device report sends
/// three clicks. An event with no raw delta is one notch, the per-event floor
/// moonlight-qt applies on macOS.
///
/// Notches that macOS merges while the main thread is late still arrive as
/// one. Measured on macOS 27 with five synthetic one-line wheel events posted
/// to a process that wasn't reading its queue: the one merged event had a
/// line delta of 5 & a raw delta of 1. The line delta is the only sum, & it
/// carries the acceleration.
public struct ScrollAccumulator: Sendable {
    private var verticalRemainder = 0.0
    private var horizontalRemainder = 0.0
    private var lastInputWasPrecise: Bool?

    public init() {}

    /// `wheelCountHorizontal` & `wheelCountVertical` are the event's raw wheel
    /// deltas, read only for a wheel. Zero means the event carried none.
    public mutating func consume(horizontal: Double,
                                 vertical: Double,
                                 precise: Bool,
                                 phase: PointerGesturePhase = .none,
                                 momentumPhase: PointerGesturePhase = .none,
                                 wheelCountHorizontal: Double = 0,
                                 wheelCountVertical: Double = 0) -> ScrollTranslation {
        // A began physical phase marks a new gesture. A began momentum phase
        // belongs to the physical gesture that just ended and keeps its tail.
        if phase == .began {
            clearRemainders()
        }
        if lastInputWasPrecise != nil, lastInputWasPrecise != precise {
            clearRemainders()
        }
        lastInputWasPrecise = precise

        if !precise {
            return ScrollTranslation(
                vertical: Self.notchClicks(vertical, count: wheelCountVertical),
                horizontal: Self.notchClicks(horizontal, count: wheelCountHorizontal),
                precise: false)
        }

        let scale = MouseEventTranslator.highResolutionUnitsPerPoint
        let verticalAmount = Self.consumeAxis(vertical * scale,
                                              precise: precise,
                                              remainder: &verticalRemainder)
        let horizontalAmount = Self.consumeAxis(horizontal * scale,
                                                precise: precise,
                                                remainder: &horizontalRemainder)

        if phase == .cancelled
            || momentumPhase == .ended
            || momentumPhase == .cancelled {
            clearRemainders()
        }

        return ScrollTranslation(vertical: verticalAmount,
                                 horizontal: horizontalAmount,
                                 precise: precise)
    }

    public mutating func reset() {
        clearRemainders()
        lastInputWasPrecise = nil
    }

    private mutating func clearRemainders() {
        verticalRemainder = 0
        horizontalRemainder = 0
    }

    /// One click per notch, whatever fraction acceleration reported.
    ///
    /// The direction is the delta's, because that's the one the natural
    /// scrolling setting has been applied to. The size is the raw count, held
    /// between one notch & the lines macOS itself scrolled for the event: a
    /// device whose raw unit is finer than a notch then sends no more
    /// than an unmodified Mac app would have scrolled.
    private static func notchClicks(_ amount: Double, count: Double) -> Int16 {
        guard !amount.isNaN, amount != 0 else { return 0 }
        var notches = 1.0
        if count.isFinite {
            let lines = max(abs(amount).rounded(.up), 1)
            notches = min(max(abs(count).rounded(), 1), lines, Double(Int8.max))
        }
        return amount.sign == .minus ? -Int16(notches) : Int16(notches)
    }

    private static func consumeAxis(_ amount: Double,
                                    precise: Bool,
                                    remainder: inout Double) -> Int16 {
        guard !amount.isNaN else { return 0 }
        let total = remainder + amount
        guard total.isFinite else {
            remainder = 0
            if precise {
                return total.sign == .minus ? .min : .max
            }
            return total.sign == .minus ? Int16(Int8.min) : Int16(Int8.max)
        }

        let integral = total.rounded(.towardZero)
        let lower = precise ? Double(Int16.min) : Double(Int8.min)
        let upper = precise ? Double(Int16.max) : Double(Int8.max)
        if integral > upper {
            remainder = 0
            return Int16(upper)
        }
        if integral < lower {
            remainder = 0
            return Int16(lower)
        }
        remainder = total - integral
        return Int16(integral)
    }
}

/// An absolute pointer position in the protocol's top-left coordinate space.
public struct PointerPositionSample: Sendable, Equatable {
    public var x: Int16
    public var y: Int16
    public var referenceWidth: Int16
    public var referenceHeight: Int16

    /// Converts an AppKit bottom-left position inside a viewport of the given
    /// size to the protocol's top-left one.
    ///
    /// The position is scaled to the 32,767-unit plane the host maps onto its
    /// desktop, the one ``init(normalizedTopLeftX:normalizedTopLeftY:)`` uses.
    /// In whole points against a plane the size of the viewport, a
    /// 1470-point-wide viewport showing a 3440-pixel desktop would move the
    /// host cursor 2.3 pixels a step. On the scaled plane a step there is 0.1
    /// of a host pixel, & the half points a Retina display reports survive.
    public init?(appKitX: Double,
                 appKitY: Double,
                 referenceWidth: Double,
                 referenceHeight: Double) {
        guard appKitX.isFinite, appKitY.isFinite,
              referenceWidth.isFinite, referenceHeight.isFinite,
              referenceWidth > 0, referenceHeight > 0 else {
            return nil
        }
        self.init(normalizedTopLeftX: appKitX / referenceWidth,
                  normalizedTopLeftY: (referenceHeight - appKitY) / referenceHeight)
    }

    /// Builds the canonical one-shot position used to synchronize cursor
    /// ownership. This is deliberately independent of the configured pointer
    /// mode: relative mode still needs one absolute starting point before its
    /// deltas have an unambiguous meaning.
    public init?(normalizedTopLeftX: Double, normalizedTopLeftY: Double) {
        guard normalizedTopLeftX.isFinite, normalizedTopLeftY.isFinite else {
            return nil
        }
        let extent = Double(Int16.max)
        referenceWidth = .max
        referenceHeight = .max
        x = Int16((min(max(normalizedTopLeftX, 0), 1) * extent).rounded())
        y = Int16((min(max(normalizedTopLeftY, 0), 1) * extent).rounded())
    }
}

public enum NativeTouchDeliveryResult: Sendable, Equatable {
    case sent
    case unsupported
    case failed(Int32)
}

public enum PointerSinkEvent: Sendable, Equatable {
    case relativeMotion(RelativePointerDelta)
    /// A relative delta applied to Moonlight's virtual absolute cursor. The
    /// reference plane is the full signed 15-bit range in both dimensions.
    case relativeMotionAsPosition(RelativePointerDelta)
    case absolutePosition(PointerPositionSample)
    case verticalScroll(Int8)
    case horizontalScroll(Int8)
    case verticalHighResolutionScroll(Int16)
    case horizontalHighResolutionScroll(Int16)
    case touch(EncodedTrackpadTouch)
}

/// Receives already-translated protocol values.
public protocol PointerEventSink: Sendable {
    func sendRelativeMotion(_ delta: RelativePointerDelta)
    func sendRelativeMotionAsPosition(_ delta: RelativePointerDelta)
    func sendAbsolutePosition(_ sample: PointerPositionSample)
    func sendVerticalScroll(clicks: Int8)
    func sendHorizontalScroll(clicks: Int8)
    func sendVerticalHighResolutionScroll(amount: Int16)
    func sendHorizontalHighResolutionScroll(amount: Int16)
    func sendTouch(_ touch: EncodedTrackpadTouch) -> Int32
}

/// Production sink for the moonlight-common-c input queue.
public struct MoonlightPointerEventSink: PointerEventSink {
    public init() {}

    public func sendRelativeMotion(_ delta: RelativePointerDelta) {
        _ = LiSendMouseMoveEvent(delta.x, delta.y)
    }

    public func sendRelativeMotionAsPosition(_ delta: RelativePointerDelta) {
        _ = LiSendMouseMoveAsMousePositionEvent(
            delta.x, delta.y, Int16.max, Int16.max)
    }

    public func sendAbsolutePosition(_ sample: PointerPositionSample) {
        _ = LiSendMousePositionEvent(sample.x, sample.y,
                                     sample.referenceWidth, sample.referenceHeight)
    }

    public func sendVerticalScroll(clicks: Int8) {
        _ = LiSendScrollEvent(clicks)
    }

    public func sendHorizontalScroll(clicks: Int8) {
        _ = LiSendHScrollEvent(clicks)
    }

    public func sendVerticalHighResolutionScroll(amount: Int16) {
        _ = LiSendHighResScrollEvent(amount)
    }

    public func sendHorizontalHighResolutionScroll(amount: Int16) {
        _ = LiSendHighResHScrollEvent(amount)
    }

    public func sendTouch(_ touch: EncodedTrackpadTouch) -> Int32 {
        LiSendTouchEvent(touch.eventType, touch.pointerID,
                         touch.normalizedX, touch.normalizedY, touch.pressure,
                         0, 0, UInt16.max)
    }
}

/// Lock-backed sink used by translation tests.
public final class RecordingPointerEventSink: PointerEventSink, Sendable {
    private struct State: Sendable {
        var events: [PointerSinkEvent] = []
        var touchResult: Int32
    }

    private let state: Mutex<State>

    public init(touchResult: Int32 = 0) {
        state = Mutex(State(touchResult: touchResult))
    }

    public var events: [PointerSinkEvent] {
        state.withLock { $0.events }
    }

    public var touchResult: Int32 {
        get { state.withLock { $0.touchResult } }
        set { state.withLock { $0.touchResult = newValue } }
    }

    public func sendRelativeMotion(_ delta: RelativePointerDelta) {
        record(.relativeMotion(delta))
    }

    public func sendRelativeMotionAsPosition(_ delta: RelativePointerDelta) {
        record(.relativeMotionAsPosition(delta))
    }

    public func sendAbsolutePosition(_ sample: PointerPositionSample) {
        record(.absolutePosition(sample))
    }

    public func sendVerticalScroll(clicks: Int8) {
        record(.verticalScroll(clicks))
    }

    public func sendHorizontalScroll(clicks: Int8) {
        record(.horizontalScroll(clicks))
    }

    public func sendVerticalHighResolutionScroll(amount: Int16) {
        record(.verticalHighResolutionScroll(amount))
    }

    public func sendHorizontalHighResolutionScroll(amount: Int16) {
        record(.horizontalHighResolutionScroll(amount))
    }

    public func sendTouch(_ touch: EncodedTrackpadTouch) -> Int32 {
        state.withLock {
            $0.events.append(.touch(touch))
            return $0.touchResult
        }
    }

    private func record(_ event: PointerSinkEvent) {
        state.withLock { $0.events.append(event) }
    }
}

/// Stateful pointer translation independent of `NSEvent`.
public struct PointerInputPipeline: Sendable {
    public static let pinchToHighResolutionScrollScale = 1_200.0

    public var configuration: PointerInputConfiguration
    public private(set) var lastNativeTouchResult: NativeTouchDeliveryResult?

    private let sink: any PointerEventSink
    private var relativeAccumulator = RelativePointerAccumulator()
    /// Fractions in Moonlight's high-resolution virtual cursor plane. This is
    /// separate from ordinary relative input so switching between a game and
    /// the desktop cannot carry rounding debt across transport modes.
    private var relativePositionAccumulator = RelativePointerAccumulator()
    private var scrollAccumulator = ScrollAccumulator()
    private var magnificationRemainder = 0.0

    public init(configuration: PointerInputConfiguration = PointerInputConfiguration(),
                sink: any PointerEventSink = MoonlightPointerEventSink()) {
        self.configuration = configuration
        self.sink = sink
    }

    public mutating func handleRelativeMotion(deltaX: Double, deltaY: Double) {
        guard configuration.pointerMode == .relative else { return }
        let translated = relativeAccumulator.consume(
            deltaX: deltaX, deltaY: deltaY, sensitivity: configuration.sensitivity)
        if translated.x != 0 || translated.y != 0 {
            sink.sendRelativeMotion(translated)
        }
    }

    /// Sends relative motion through Moonlight's virtual absolute cursor.
    /// Scaling into the full 15-bit plane preserves sub-viewport fractions and
    /// keeps final host rounding below one pixel even when the Serval viewport
    /// is much smaller than the Windows desktop.
    @discardableResult
    public mutating func handleRelativeMotionAsPosition(
        deltaX: Double,
        deltaY: Double,
        viewportWidth: Double,
        viewportHeight: Double
    ) -> Bool {
        guard configuration.pointerMode == .relative,
              viewportWidth.isFinite, viewportHeight.isFinite,
              viewportWidth > 0, viewportHeight > 0 else { return false }
        let extent = Double(Int16.max)
        let translated = relativePositionAccumulator.consume(
            deltaX: deltaX * extent / viewportWidth,
            deltaY: deltaY * extent / viewportHeight,
            sensitivity: 1)
        if translated.x != 0 || translated.y != 0 {
            sink.sendRelativeMotionAsPosition(translated)
        }
        return true
    }

    /// Starts a new virtual-cursor segment after acquisition or a game-to-
    /// desktop transition. Ordinary relative rounding remains untouched.
    public mutating func resetRelativeMotionAsPosition() {
        relativePositionAccumulator.reset()
    }

    @discardableResult
    public mutating func handleAbsolutePosition(appKitX: Double,
                                                appKitY: Double,
                                                referenceWidth: Double,
                                                referenceHeight: Double) -> Bool {
        guard configuration.pointerMode == .absolute,
              let sample = PointerPositionSample(
                appKitX: appKitX, appKitY: appKitY,
                referenceWidth: referenceWidth, referenceHeight: referenceHeight) else {
            return false
        }
        sink.sendAbsolutePosition(sample)
        return true
    }

    /// Sends one absolute synchronization point without changing pointer mode.
    /// Normal absolute input remains mode-gated by
    /// ``handleAbsolutePosition(appKitX:appKitY:referenceWidth:referenceHeight:)``.
    @discardableResult
    public func synchronizeAbsolutePosition(normalizedTopLeftX: Double,
                                            normalizedTopLeftY: Double) -> Bool {
        guard let sample = PointerPositionSample(
            normalizedTopLeftX: normalizedTopLeftX,
            normalizedTopLeftY: normalizedTopLeftY) else {
            return false
        }
        sink.sendAbsolutePosition(sample)
        return true
    }

    public mutating func handleScroll(horizontal: Double,
                                      vertical: Double,
                                      precise: Bool,
                                      phase: PointerGesturePhase = .none,
                                      momentumPhase: PointerGesturePhase = .none,
                                      wheelCountHorizontal: Double = 0,
                                      wheelCountVertical: Double = 0) {
        // The touch mapping reinterprets *trackpad* scrolling as native
        // contacts, so it swallows the scroll those two fingers would have
        // produced. A mouse wheel is not a gesture and has no contacts to be
        // sent instead: swallowing it too left anyone on a real mouse unable to
        // scroll at all, from a setting whose own label is "what two fingers
        // do". `precise` is what tells them apart, a trackpad reporting
        // continuous deltas and a wheel reporting notched ones.
        guard configuration.gestureMapping == .scroll || !precise else { return }
        let translated = scrollAccumulator.consume(
            horizontal: horizontal, vertical: vertical, precise: precise,
            phase: phase, momentumPhase: momentumPhase,
            wheelCountHorizontal: wheelCountHorizontal,
            wheelCountVertical: wheelCountVertical)
        sendScroll(translated)
    }

    public mutating func handleMagnify(_ magnification: Double) {
        guard configuration.gestureMapping == .scroll, !magnification.isNaN else { return }
        let total = magnificationRemainder
            + magnification * Self.pinchToHighResolutionScrollScale
        let amount: Int16
        if !total.isFinite {
            magnificationRemainder = 0
            amount = total.sign == .minus ? .min : .max
        } else {
            let integral = total.rounded(.towardZero)
            if integral > Double(Int16.max) {
                magnificationRemainder = 0
                amount = .max
            } else if integral < Double(Int16.min) {
                magnificationRemainder = 0
                amount = .min
            } else {
                magnificationRemainder = total - integral
                amount = Int16(integral)
            }
        }
        if amount != 0 {
            sink.sendVerticalHighResolutionScroll(amount: amount)
        }
    }

    @discardableResult
    public mutating func handleTrackpadTouches(
        _ samples: [TrackpadTouchSample]
    ) -> NativeTouchDeliveryResult? {
        guard configuration.gestureMapping == .touch else { return nil }
        var result: NativeTouchDeliveryResult?
        for sample in samples {
            let status = sink.sendTouch(Self.encoded(sample))
            result = Self.deliveryResult(status)
            lastNativeTouchResult = result
            if status != 0 {
                break
            }
        }
        return result
    }

    @discardableResult
    public mutating func cancelAllTrackpadTouches() -> NativeTouchDeliveryResult? {
        guard configuration.gestureMapping == .touch else { return nil }
        let cancelAll = EncodedTrackpadTouch(
            eventType: UInt8(LI_TOUCH_EVENT_CANCEL_ALL),
            pointerID: 0, normalizedX: 0, normalizedY: 0, pressure: 0)
        let status = sink.sendTouch(cancelAll)
        let result = Self.deliveryResult(status)
        lastNativeTouchResult = result
        return result
    }

    public mutating func reset() {
        relativeAccumulator.reset()
        relativePositionAccumulator.reset()
        scrollAccumulator.reset()
        magnificationRemainder = 0
    }

    private func sendScroll(_ translated: ScrollTranslation) {
        if translated.precise {
            if translated.vertical != 0 {
                sink.sendVerticalHighResolutionScroll(amount: translated.vertical)
            }
            if translated.horizontal != 0 {
                sink.sendHorizontalHighResolutionScroll(amount: translated.horizontal)
            }
        } else {
            if translated.vertical != 0 {
                sink.sendVerticalScroll(clicks: Int8(translated.vertical))
            }
            if translated.horizontal != 0 {
                sink.sendHorizontalScroll(clicks: Int8(translated.horizontal))
            }
        }
    }

    private static func encoded(_ sample: TrackpadTouchSample) -> EncodedTrackpadTouch {
        let type: UInt8
        switch sample.phase {
        case .down: type = UInt8(LI_TOUCH_EVENT_DOWN)
        case .move: type = UInt8(LI_TOUCH_EVENT_MOVE)
        case .up: type = UInt8(LI_TOUCH_EVENT_UP)
        case .cancel: type = UInt8(LI_TOUCH_EVENT_CANCEL)
        }
        return EncodedTrackpadTouch(
            eventType: type,
            pointerID: sample.pointerID,
            normalizedX: sample.normalizedX,
            normalizedY: sample.normalizedY,
            pressure: sample.pressure ?? 0)
    }

    private static func deliveryResult(_ status: Int32) -> NativeTouchDeliveryResult {
        if status == 0 {
            return .sent
        }
        if status == Int32(LI_ERR_UNSUPPORTED) {
            return .unsupported
        }
        return .failed(status)
    }
}

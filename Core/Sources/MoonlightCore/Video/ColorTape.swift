import Foundation
import Synchronization

/// One second of the colour path, as measured rather than as reasoned about.
///
/// Every HDR defect this client has shipped a fix for was diagnosed from a
/// theory and a 1 Hz tape that could not see the thing being theorised about:
/// `hdrAct` samples once a second, so a signal alternating between samples
/// reads as a constant. This records the transitions themselves, at the
/// instant and on the thread they happen, so "the picture flashes several
/// times a second" becomes a number instead of an argument.
public struct ColorSample: Sendable, Equatable {
    public init() {}

    /// Frames this second whose resolved colorimetry was Rec. 2020 PQ.
    public var pqFrames = 0
    /// Frames this second whose resolved colorimetry was any SDR shape.
    public var sdrFrames = 0
    /// Times the resolved colorimetry differed from the previous frame's.
    /// Non-zero here while the picture flashes means the *content* tag is
    /// alternating; zero means the flashing is not the frame tags.
    public var tagChanges = 0
    /// Times the raw per-frame `hdrActive` bit from the core changed. Tracked
    /// apart from ``tagChanges`` because an 8-bit stream never resolves to PQ
    /// however the bit moves, so the two answer different questions.
    public var hdrBitChanges = 0
    /// Times this client wrote the display layer's dynamic range.
    public var layerWrites = 0
    /// HDR mastering metadata reads that validated, and reads rejected for
    /// zero mastering luminance.
    public var metadataAccepted = 0
    public var metadataRejected = 0
    /// `setHdrMode` pushes the host sent over the control stream.
    public var hostPushes = 0
    /// Times the display renderer was found failed and flushed. A flush clears
    /// what is on screen, so a non-zero count here at frame rate is a black
    /// flash per frame.
    public var rendererFlushes = 0
    /// Sparse decoded-luma reads made behind Advanced Profiling. These inspect
    /// the pixels before they reach CoreAnimation, so a moving range here with
    /// steady HDR tags and layer state proves the brightness change arrived in
    /// the decoded picture rather than being introduced by macOS afterward.
    public var lumaSamples = 0
    public var lumaMeanMin = 0.0
    public var lumaMeanMax = 0.0
    /// Largest absolute change in mean decoded luma between sampled frames.
    public var lumaMaxJump = 0.0
    /// Largest median per-pixel shift where at least three quarters of the
    /// sampled picture moved in the same direction.
    public var lumaMaxPulse = 0.0
    public var lumaPulseCount = 0
    /// Frames the bounded probe declined because its one background read was
    /// still outstanding.
    public var lumaSamplesSkipped = 0
    /// Transition lines drained from the ring, oldest first, each stamped with
    /// milliseconds since the stream's first frame. Empty unless Advanced
    /// Profiling is on.
    public var events: [String] = []
    /// Transitions dropped because the ring was full this second.
    public var eventsDropped = 0

    /// Whether anything at all moved this second, so a quiet second can be
    /// left out of the log instead of filling it with zeroes.
    public var isQuiet: Bool {
        tagChanges == 0 && hdrBitChanges == 0 && layerWrites == 0
            && metadataRejected == 0 && hostPushes == 0 && rendererFlushes == 0
    }
}

/// Records colour-path transitions from whichever thread they happen on, and
/// hands the last second's worth to the statistics sampler.
///
/// Counters are unconditional: an atomic add on the frame path costs less than
/// the branch that would skip it. The event ring allocates a string per
/// transition, so it is gated on Advanced Profiling
/// (``setRecordsEvents(_:)``), which is where a measurable cost is the point.
final class ColorTape: Sendable {
    /// Transition lines held between 1 Hz drains. A stream flashing at frame
    /// rate could produce hundreds a second; past this the count keeps rising
    /// in `eventsDropped` and the log stays readable.
    private static let ringCapacity = 512

    private let pq = Atomic<Int>(0)
    private let sdr = Atomic<Int>(0)
    private let tagChanges = Atomic<Int>(0)
    private let hdrBitChanges = Atomic<Int>(0)
    private let layerWrites = Atomic<Int>(0)
    private let metadataAccepted = Atomic<Int>(0)
    private let metadataRejected = Atomic<Int>(0)
    private let hostPushes = Atomic<Int>(0)
    private let rendererFlushes = Atomic<Int>(0)
    private let lumaSkipped = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)
    private let recordsEvents = Atomic<Bool>(false)

    /// The ring, and the epoch transitions are stamped against.
    private let ring = Mutex<[String]>([])
    private let luma = Mutex(LumaState())
    private let epochNanoseconds = Atomic<UInt64>(0)

    /// Turns the per-transition event ring on for a profiling session. The
    /// counters run either way.
    func setRecordsEvents(_ on: Bool) {
        recordsEvents.store(on, ordering: .relaxed)
    }

    /// Anchors the millisecond stamps, at stream start.
    func begin(atNanoseconds now: UInt64) {
        epochNanoseconds.store(now, ordering: .relaxed)
        lumaSkipped.store(0, ordering: .relaxed)
        ring.withLock { $0.removeAll(keepingCapacity: true) }
        luma.withLock { $0 = LumaState() }
    }

    // MARK: - Recording, from the frame and control threads

    func countFrame(isHDR: Bool) {
        // Branch rather than select the counter: `Atomic` is noncopyable, so a
        // ternary that yields one consumes it.
        if isHDR {
            pq.wrappingAdd(1, ordering: .relaxed)
        } else {
            sdr.wrappingAdd(1, ordering: .relaxed)
        }
    }

    /// A transition. `kind` is a short fixed tag so the drained lines group
    /// with `grep`; `detail` says what changed to what.
    func note(_ kind: Kind, _ detail: @autoclosure () -> String, atNanoseconds now: UInt64) {
        switch kind {
        case .tag: tagChanges.wrappingAdd(1, ordering: .relaxed)
        case .hdrBit: hdrBitChanges.wrappingAdd(1, ordering: .relaxed)
        case .layer: layerWrites.wrappingAdd(1, ordering: .relaxed)
        case .metadataAccepted: metadataAccepted.wrappingAdd(1, ordering: .relaxed)
        case .metadataRejected: metadataRejected.wrappingAdd(1, ordering: .relaxed)
        case .hostPush: hostPushes.wrappingAdd(1, ordering: .relaxed)
        case .flush: rendererFlushes.wrappingAdd(1, ordering: .relaxed)
        }
        appendEvent(kind.rawValue, detail(), atNanoseconds: now)
    }

    /// Records one sparse read of the decoded luma plane. Advanced Profiling
    /// owns the caller, so unlike the colour counters this never runs when the
    /// feature is off. `values` contains the same fixed grid on every frame.
    func recordLuma(_ values: [Double], atNanoseconds now: UInt64) {
        guard !values.isEmpty else { return }
        let sorted = values.sorted()
        let mean = values.reduce(0, +) / Double(values.count)
        let low = sorted[sorted.count / 10]
        let high = sorted[min(sorted.count - 1, sorted.count * 9 / 10)]

        let movement = luma.withLock { state -> (shift: Double, agreement: Double) in
            var shift = 0.0
            var agreement = 0.0
            if state.previous.count == values.count {
                var differences = zip(values, state.previous).map(-)
                differences.sort()
                shift = differences[differences.count / 2]
                let positive = differences.lazy.filter { $0 > 0.001 }.count
                let negative = differences.lazy.filter { $0 < -0.001 }.count
                agreement = Double(max(positive, negative)) / Double(differences.count)
            }

            state.samples += 1
            state.minimum = min(state.minimum, mean)
            state.maximum = max(state.maximum, mean)
            if let previousMean = state.previousMean {
                state.maxJump = max(state.maxJump, abs(mean - previousMean))
            }
            if agreement >= 0.75, abs(shift) >= 0.005 {
                state.pulses += 1
                state.maxPulse = max(state.maxPulse, abs(shift))
            }
            state.previousMean = mean
            state.previous = values
            return (shift, agreement)
        }

        appendEvent("luma", String(format: "y=%.4f p10=%.4f p90=%.4f shift=%+.4f agree=%.2f",
                                    mean, low, high, movement.shift, movement.agreement),
                    atNanoseconds: now)
    }

    func countLumaSampleSkipped() {
        lumaSkipped.wrappingAdd(1, ordering: .relaxed)
    }

    private func appendEvent(_ kind: String, _ detail: String, atNanoseconds now: UInt64) {
        guard recordsEvents.load(ordering: .relaxed) else { return }
        let epoch = epochNanoseconds.load(ordering: .relaxed)
        let milliseconds = epoch == 0 ? 0 : Double(now &- epoch) / 1_000_000
        let line = String(format: "%9.1f %@ %@", milliseconds, kind, detail)
        ring.withLock { ring in
            guard ring.count < Self.ringCapacity else {
                dropped.wrappingAdd(1, ordering: .relaxed)
                return
            }
            ring.append(line)
        }
    }

    enum Kind: String, Sendable {
        case tag        // resolved per-frame colorimetry changed
        case hdrBit     // the core's raw hdrActive bit changed
        case layer      // this client wrote the layer's dynamic range
        case metadataAccepted = "md+"
        case metadataRejected = "md-"
        case hostPush   = "push"
        case flush      // display renderer was failed and got flushed
    }

    // MARK: - Draining, from the 1 Hz sampler

    /// The last second, resetting every window. Called once a second from the
    /// statistics sampler and nowhere else, so the windows never fragment.
    func take() -> ColorSample {
        var sample = ColorSample()
        sample.pqFrames = pq.exchange(0, ordering: .relaxed)
        sample.sdrFrames = sdr.exchange(0, ordering: .relaxed)
        sample.tagChanges = tagChanges.exchange(0, ordering: .relaxed)
        sample.hdrBitChanges = hdrBitChanges.exchange(0, ordering: .relaxed)
        sample.layerWrites = layerWrites.exchange(0, ordering: .relaxed)
        sample.metadataAccepted = metadataAccepted.exchange(0, ordering: .relaxed)
        sample.metadataRejected = metadataRejected.exchange(0, ordering: .relaxed)
        sample.hostPushes = hostPushes.exchange(0, ordering: .relaxed)
        sample.rendererFlushes = rendererFlushes.exchange(0, ordering: .relaxed)
        sample.lumaSamplesSkipped = lumaSkipped.exchange(0, ordering: .relaxed)
        luma.withLock { state in
            sample.lumaSamples = state.samples
            if state.samples > 0 {
                sample.lumaMeanMin = state.minimum
                sample.lumaMeanMax = state.maximum
            }
            sample.lumaMaxJump = state.maxJump
            sample.lumaMaxPulse = state.maxPulse
            sample.lumaPulseCount = state.pulses
            state.samples = 0
            state.minimum = .infinity
            state.maximum = 0
            state.maxJump = 0
            state.maxPulse = 0
            state.pulses = 0
        }
        sample.eventsDropped = dropped.exchange(0, ordering: .relaxed)
        sample.events = ring.withLock { ring in
            defer { ring.removeAll(keepingCapacity: true) }
            return ring
        }
        return sample
    }
}

private struct LumaState: Sendable {
    var samples = 0
    var minimum = Double.infinity
    var maximum = 0.0
    var maxJump = 0.0
    var maxPulse = 0.0
    var pulses = 0
    var previousMean: Double?
    var previous: [Double] = []
}

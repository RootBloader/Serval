import Foundation
import Synchronization

/// Where encoded microphone packets go.
///
/// A protocol so Core can be tested without a host, a socket, or the C core.
/// The real implementation hands the bytes to moonlight-common-c, which puts
/// them on the audio socket alongside the keepalive pings it already sends.
public protocol MicrophonePacketSink: AnyObject, Sendable {
    /// Sends one Opus packet. Called from the encode thread, roughly every
    /// 20 ms. Must not block: a sink that waits on the network stalls capture
    /// and the ring backs up behind it.
    func sendMicrophonePacket(_ packet: UnsafeRawBufferPointer)
}

/// The whole outgoing microphone: capture, effect, encode, send.
///
/// ### Shape
///
/// The input callback converts and writes to a ring. The encode thread drains
/// whole Opus frames from it, optionally runs the Xbox 360 effect, encodes, and
/// sends.
/// Splitting it that way keeps the expensive half off the HAL's I/O thread,
/// which is the same reason the playback path decodes on the core's audio
/// thread and renders on Core Audio's.
///
/// ### Failure is always soft
///
/// Nothing here can stop a stream. The playback path already treats an engine
/// that will not start as a silent stream rather than a dropped connection;
/// a microphone is one step further from essential, so every failure logs once
/// and leaves the mic off. That is the whole error policy.
public final class MicrophoneStream: @unchecked Sendable {
    // @unchecked because the encoder and effect are owned by the encode thread
    // and the rest is atomics. Nothing here is touched concurrently except
    // through the atomics below.

    /// Whether the Xbox 360 effect is applied to outgoing audio.
    ///
    /// An `Atomic` rather than a field behind a lock, for the same reason
    /// `RenderState.target` is one: the encode thread reads it every frame and
    /// a menu click must never be able to stall that read.
    private let effectEnabled = Atomic<Bool>(false)
    private let running = Atomic<Bool>(false)
    /// Counts encode threads started. Each thread carries the value it was
    /// started with and exits when this has moved on, so a thread that was slow
    /// to notice `running` fall can never overlap the next start's thread: two
    /// consumers on the one-reader capture ring would tear frames and double
    /// count.
    private let generation = Atomic<Int>(0)
    /// Cumulative, for the one summary line written at stop.
    private let packetsSent = Atomic<Int>(0)
    private let framesDropped = Atomic<Int>(0)
    /// Loudest sample seen since the last start, scaled by 10000 because
    /// `Atomic` carries an integer and a float would need a bit-pattern dance
    /// for no benefit.
    ///
    /// This exists because a microphone that is capturing silence and a
    /// microphone that is not capturing at all produce identical counters: the
    /// packets still flow, the encoder still encodes, and the host still plays
    /// exactly what it was sent. Without a level there is no way to tell a dead
    /// input node from a quiet room.
    private let peakScaled = Atomic<Int>(0)
    /// Whether a level worth calling audio has been seen, so the fact is
    /// logged once rather than per packet.
    private let heardSomething = Atomic<Bool>(false)
    /// Whether to measure the signal at all.
    ///
    /// Off by default because measuring costs a pass over every sample on the
    /// encode thread, and the lifecycle lines say everything an ordinary run
    /// needs. Advanced Profiling turns it on, the same bargain the per-second
    /// `[TAPE]` numbers and the main-thread stall probe make.
    private let measuresSignal = Atomic<Bool>(false)

    private let configuration: OpusEncoderConfiguration
    private let makeEncoder: @Sendable (OpusEncoderConfiguration) throws -> any OpusEncoding
    /// Internal rather than private so a test can put samples in the ring and
    /// drive the encode loop without a microphone. Nothing outside the module
    /// touches it.
    let capture: MicrophoneCapture
    private var worker: Thread?

    /// Injection point, the same shape as ``AudioEngineRenderer/init(makeDecoder:)``:
    /// a test supplies an encoder that records what it was handed rather than
    /// one that really encodes.
    init(configuration: OpusEncoderConfiguration = .microphone,
         makeEncoder: @escaping @Sendable (OpusEncoderConfiguration) throws -> any OpusEncoding) {
        self.configuration = configuration
        self.makeEncoder = makeEncoder
        self.capture = MicrophoneCapture(configuration: configuration)
    }

    public convenience init() {
        self.init(configuration: .microphone) { try LibOpusEncoder(configuration: $0) }
    }

    /// True while audio is being captured and sent.
    public var isRunning: Bool { running.load(ordering: .relaxed) }

    /// Turns the effect on or off. Safe from any thread; takes effect on the
    /// next frame.
    public func setEffectEnabled(_ enabled: Bool) {
        let previous = effectEnabled.exchange(enabled, ordering: .relaxed)
        guard previous != enabled, isRunning else { return }
        ServalLog.event(.microphoneEffectToggled,
                        "Xbox 360 voice effect \(enabled ? "on" : "off").")
    }

    public var isEffectEnabled: Bool { effectEnabled.load(ordering: .relaxed) }

    /// Starts capturing from the preferred device, or the system default when
    /// that one is not attached.
    ///
    /// Returns false when the microphone could not start, having already logged
    /// why. The caller carries on with the stream regardless.
    @discardableResult
    public func start(preferredUID: String?,
                      sink: any MicrophonePacketSink,
                      measuresSignal signalMeasurement: Bool = false) -> Bool {
        guard !isRunning else { return true }

        guard let device = MicrophoneDevices.resolve(preferredUID: preferredUID) else {
            ServalLog.failure(.microphoneUnavailable,
                              "No microphone is attached, so nothing is being sent to the host.")
            return false
        }
        if let preferredUID, device.uid != preferredUID {
            ServalLog.event(.microphoneDeviceSubstituted, """
                The chosen microphone is not attached; using \(device.name) instead. \
                Reconnecting it restores the choice.
                """)
        }

        let encoder: any OpusEncoding
        do {
            encoder = try makeEncoder(configuration)
        } catch {
            ServalLog.failure(.microphoneUnavailable, "No Opus encoder for the microphone: \(error).")
            return false
        }

        do {
            // The preference goes with it, not just the device it resolved to:
            // an interface that is unplugged and plugged back in mid-stream is
            // resolved again by the capture path, and it can only prefer what
            // the user chose if it knows what that was.
            try capture.start(device: device, preferredUID: preferredUID)
        } catch {
            ServalLog.failure(.microphoneUnavailable,
                              "\(device.name) would not open: \(Self.describe(error))")
            return false
        }

        measuresSignal.store(signalMeasurement, ordering: .relaxed)
        startEncoding(encoder: encoder, sink: sink)

        let hardware = capture.hardware.map { "\($0), converted to " } ?? ""
        ServalLog.event(.microphoneStarted, """
            Microphone \(device.name) gives \(hardware)\(configuration.sampleRate) Hz, \
            \(configuration.channelCount) ch, \(configuration.samplesPerFrame) samples per packet, \
            \(configuration.bitrate / 1000) kbps.
            """)
        return true
    }

    /// Starts the encode thread against an already-running capture.
    ///
    /// Split out from ``start(preferredUID:sink:)`` so the two halves are
    /// separable: opening hardware and encoding what it produced are different
    /// jobs with different failure modes, and a test can exercise the second
    /// by filling the ring itself.
    func startEncoding(encoder: any OpusEncoding, sink: any MicrophonePacketSink) {
        packetsSent.store(0, ordering: .relaxed)
        framesDropped.store(0, ordering: .relaxed)
        peakScaled.store(0, ordering: .relaxed)
        heardSomething.store(false, ordering: .relaxed)
        let mine = generation.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        running.store(true, ordering: .releasing)

        // A Thread rather than a DispatchQueue: this one runs a loop for the
        // life of the stream and blocks on a semaphore, which is exactly what a
        // queue's thread pool is not for.
        //
        // The sink travels with the thread rather than in a property, because
        // `stop()` would have to clear that property while this thread reads it.
        // Weak, so a microphone left running can't keep a finished session alive.
        let send: @Sendable (UnsafeRawBufferPointer) -> Void = { [weak sink] packet in
            sink?.sendMicrophonePacket(packet)
        }
        let worker = Thread { [weak self] in
            self?.drain(encoder: encoder, generation: mine, send: send)
        }
        worker.name = "com.rootbloader.serval.microphone"
        // Below the render thread and above ordinary work. Encoding a 20 ms
        // mono frame is microseconds, so this needs to be timely rather than
        // real-time, and asking for real-time would take scheduler budget from
        // the video path for no benefit.
        worker.qualityOfService = .userInitiated
        self.worker = worker
        worker.start()
    }

    /// How many packets have reached the sink since the last start.
    var sentPacketCount: Int { packetsSent.load(ordering: .relaxed) }
    /// How many frames were dropped rather than sent, for the same period.
    var droppedFrameCount: Int { framesDropped.load(ordering: .relaxed) }

    /// Stops capturing and sending. Safe to call when not running.
    public func stop() {
        guard running.exchange(false, ordering: .acquiringAndReleasing) else { return }

        // Stop the producer first so the drain loop sees a quiet ring, then
        // wake it so it notices `running` went false instead of waiting out its
        // timeout.
        capture.stop()
        capture.available.signal()
        worker = nil

        let peak = peakScaled.load(ordering: .relaxed)
        let level = measuresSignal.load(ordering: .relaxed)
            ? " loudest sample \(peak) of 10000\(peak <= 100 ? " (the device gave nothing but silence)" : "")."
            : " Turn on Advanced Profiling for signal levels."
        ServalLog.event(.microphoneStopped, """
            Microphone stopped after \(packetsSent.load(ordering: .relaxed)) packets, \
            \(framesDropped.load(ordering: .relaxed)) frames dropped.\(level)
            """)
    }

    /// The encode thread. Drains whole frames, applies the effect, encodes,
    /// sends.
    private func drain(encoder: any OpusEncoding,
                       generation mine: Int,
                       send: (UnsafeRawBufferPointer) -> Void) {
        let frameSamples = configuration.samplesPerFrame * configuration.channelCount
        // Both buffers allocated once, before the loop.
        var pcm = [Float](repeating: 0, count: frameSamples)
        var packet = [UInt8](repeating: 0, count: OpusEncoderConfiguration.maximumPacketBytes)
        var effect = XboxThreeSixtyVoice(sampleRate: Double(configuration.sampleRate))
        // Tracks what the encoder is currently set to, so the bitrate is
        // written only when the effect actually changes rather than per frame.
        var effectApplied = false

        while isCurrent(mine) {
            // A timeout rather than a plain wait so a stalled or silent device
            // cannot wedge the thread past `stop()`.
            _ = capture.available.wait(timeout: .now() + .milliseconds(250))

            // Each packet leaves as soon as it's whole. A callback longer than
            // 20 ms, such as 512 frames at 16 kHz, can complete two at once.
            // Spacing those out would only delay the second.
            while isCurrent(mine),
                  capture.samples.depthFrames >= configuration.samplesPerFrame {
                let read = pcm.withUnsafeMutableBufferPointer { capture.samples.read(into: $0) }
                // This thread is the only reader and the producer only adds, so
                // a depth of one whole frame guarantees a whole-frame read. If
                // that ever stops being true, drop the frame rather than encode
                // a torn one.
                guard read == frameSamples else {
                    framesDropped.wrappingAdd(1, ordering: .relaxed)
                    continue
                }

                // Measured before the effect, so this is what the device gave
                // rather than what the effect left behind. Skipped entirely
                // unless Advanced Profiling asked for it.
                if measuresSignal.load(ordering: .relaxed) {
                    var peak: Float = 0
                    for sample in pcm where abs(sample) > peak { peak = abs(sample) }
                    let scaled = Int(peak * 10_000)
                    if scaled > peakScaled.load(ordering: .relaxed) {
                        peakScaled.store(scaled, ordering: .relaxed)
                    }
                    // Roughly -40 dBFS: quiet speech clears it, a dead input
                    // node never does. One line, the first time it happens.
                    if scaled > 100, !heardSomething.exchange(true, ordering: .relaxed) {
                        ServalLog.event(.microphoneLevel,
                                        "The microphone is picking up sound, peak \(scaled) of 10000.")
                    }
                }

                let wanted = effectEnabled.load(ordering: .relaxed)
                if wanted != effectApplied {
                    // The rate change belongs to the encoder, not the signal,
                    // so it happens here rather than inside the effect.
                    encoder.setBitrate(wanted ? XboxThreeSixtyVoice.bitrate : configuration.bitrate)
                    if wanted { effect = XboxThreeSixtyVoice(sampleRate: Double(configuration.sampleRate)) }
                    effectApplied = wanted
                }
                if wanted {
                    pcm.withUnsafeMutableBufferPointer { effect.process($0) }
                }

                let written: Int
                do {
                    written = try pcm.withUnsafeBufferPointer { input in
                        try packet.withUnsafeMutableBytes { output in
                            try encoder.encode(input, into: output)
                        }
                    }
                } catch {
                    // One bad frame is a gap, not a broken microphone, and
                    // logging here would allocate once per frame.
                    framesDropped.wrappingAdd(1, ordering: .relaxed)
                    continue
                }
                // Checked again because `stop()` can land during the encode.
                guard written > 0, isCurrent(mine) else { continue }

                packet.withUnsafeBytes { bytes in
                    send(UnsafeRawBufferPointer(rebasing: bytes[0..<written]))
                }
                packetsSent.wrappingAdd(1, ordering: .relaxed)
            }
        }
    }

    /// Whether the encode thread started as `mine` should keep running.
    private func isCurrent(_ mine: Int) -> Bool {
        running.load(ordering: .acquiring) && generation.load(ordering: .acquiring) == mine
    }

    /// Turns a capture failure into something worth putting in a log line.
    private static func describe(_ error: any Error) -> String {
        MicrophoneCaptureError.reason(for: error)
    }
}

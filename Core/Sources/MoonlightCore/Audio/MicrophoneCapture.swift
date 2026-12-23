import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Captures one microphone into a ring buffer, at the rate and channel count
/// the encoder wants.
///
/// ### Why this is not an AVAudioEngine
///
/// ``MicrophoneInput`` opens the device's HAL audio unit itself. An engine
/// failed at this job in two ways, both measured on macOS 27.3:
///
/// - `installTap` ignores the buffer size it is given, and its header puts the
///   supported range at 100 to 400 ms. Asked for 960 frames of a built-in
///   microphone, it delivered 4800 every 96 to 107 ms, so five packets left at
///   once and then none for 100 ms. The unit delivers 512 frames every 10.7 ms.
/// - An engine pinned to a device can stop itself. Pinning is a configuration
///   change, which the engine acts on about 50 ms later. If it has started by
///   then it stops, with the format unchanged, so capture had to be restarted
///   0.2 s into the stream.
///
/// The playback engine, ``AudioEngineRenderer``, stays separate for its own
/// reason: it follows the system default output, and touching its `inputNode`
/// would tie it to an input device and fire the microphone prompt.
///
/// ### No echo cancellation
///
/// A Mac streaming through speakers can send game audio back to the host.
/// Headphones avoid it. Voice processing would need the VoiceProcessingIO
/// unit, which is one unit spanning capture and playback, and its input can't
/// be pinned to one device while its output is on another: an engine set up
/// that way failed to start with -10875, kAudioUnitErr_FailedInitialization.
/// With the output half left unconfigured it ran and delivered four callbacks
/// in sixteen seconds, every sample zero. A device picker and voice processing
/// exclude each other unless both ends share one aggregate device.
///
/// ### Any device, any configuration
///
/// The requirement is that every input device and every configuration reachable
/// through Audio MIDI Setup works with no setup: 8 through 192 kHz, one channel
/// or sixteen, and a device that changes rate or disappears while the stream is
/// running. Three pieces do that.
///
/// - ``MicrophoneCapturePlan`` turns whatever format the device reports into
///   buffer sizes, as pure arithmetic that can be checked for every rate
///   without opening anything.
/// - ``MicrophoneTap`` folds the channels down by hand and leaves only the rate
///   change to AudioConverter. Doing the channels by hand is what makes the
///   result knowable: measured with an eight-channel discrete layout carrying a
///   different constant per channel, the converter's own idea of mono was
///   channel 1's value, and it never said so. Now the rule is written down and
///   ``MicrophoneCapturePlan/downmixChannels(of:)`` says what it is.
/// - The unit's format listener and the HAL's device-list and default-input
///   changes all land in ``rebuild(after:)``, which asks
///   ``MicrophoneCaptureAction`` whether the open device still matches and
///   reopens it if not.
///
/// ### Threading
///
/// The input callback runs on the device's real-time I/O thread. It does the
/// cheapest thing that works, downmix, resample and copy, and nothing else: no
/// encode, no logging, no allocation, no lock. Whoever drains ``samples`` does
/// the expensive part. Start, stop and rebuild take ``lock``; the callback
/// never does.
final class MicrophoneCapture: @unchecked Sendable {
    // @unchecked because `input` and the preference are plain variables. The
    // lock guards them: everything that opens or closes the device holds it, so
    // a rebuild arriving from a HAL notification cannot interleave with a stop
    // from the main thread.

    /// Where converted samples land. The input callback produces and the encode
    /// thread consumes, which is the one-writer/one-reader contract the ring is
    /// built for, with the roles the opposite way round from playback.
    let samples: AudioRingBuffer

    /// Signalled whenever a callback has written, so the consumer can sleep
    /// instead of polling. Counting, so two callbacks between two drains do not
    /// lose one.
    let available = DispatchSemaphore(value: 0)

    /// Set once the device is running and cleared before it stops, so a
    /// callback that arrives during teardown writes nothing.
    ///
    /// A reference type rather than a bare `Atomic` because the callback has
    /// to share it and `Atomic` is noncopyable, so it cannot be captured out of
    /// a stored property. Sharing the box is what keeps `self` out of the
    /// closure, which is what lets `deinit` run at all.
    private let armed = ArmedFlag()

    private let configuration: OpusEncoderConfiguration
    /// The open device, or nil when nothing is open, which may not be the one
    /// asked for when a preferred microphone has been unplugged.
    private var input: MicrophoneInput?

    /// Serialises start, stop and rebuild against each other. Never taken in
    /// the input callback, which touches nothing this guards.
    private let lock = NSLock()

    /// Where a rebuild runs. The format listener is called on a HAL thread, or
    /// on this one in the middle of an open, and reopening a device belongs on
    /// neither. A serial queue also stops two triggers from rebuilding at once
    /// when an unplug fires both.
    private let rebuilds = DispatchQueue(label: "com.rootbloader.serval.microphone.rebuild",
                                         qos: .userInitiated)
    private var deviceWatch: MicrophoneDeviceWatch?

    /// Whether capture is meant to be running, read outside the lock by the
    /// triggers so an arriving notification can give up without waiting for a
    /// stop that is already in progress.
    private let wanted = Atomic<Bool>(false)
    /// The UID the user asked for, or nil for "whatever the system default is".
    /// Kept so a rebuild resolves the same way ``MicrophoneStream/start(preferredUID:sink:measuresSignal:)``
    /// did, which is what brings an unplugged interface back when it returns.
    private var preferredUID: String?
    /// Set when a rebuild failed, so the microphone going away is one line
    /// rather than one line per device change for the rest of the stream.
    private var reportedLoss = false

    /// The open device's own rate and channel count, or nil when nothing is
    /// open. This is the number worth having in the start line: everything
    /// downstream is 48 kHz mono whatever the device does, so without it a log
    /// from a 44.1 kHz interface and one from a 48 kHz headset read the same.
    var hardware: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let format = input?.format else { return nil }
        return "\(Int(format.sampleRate)) Hz, \(format.channelCount) ch"
    }

    init(configuration: OpusEncoderConfiguration = .microphone) {
        self.configuration = configuration
        // Room for half a second. The consumer wakes per callback and drains whole
        // frames, so the ring only has to absorb scheduling jitter; half a
        // second is far more than that and still a small allocation.
        let frames = configuration.sampleRate / 2
        self.samples = AudioRingBuffer(capacity: frames * configuration.channelCount,
                                       channelCount: configuration.channelCount)
    }

    deinit {
        stop()
    }

    /// Opens `device` and starts delivering samples.
    ///
    /// Throws rather than degrading, because the caller can say something
    /// useful about a microphone that would not open and a silent mic is
    /// indistinguishable from a quiet room. `preferredUID` is what the user
    /// chose, which is not always what `requested` is: pass it so a device that
    /// comes back mid-stream can be picked up again.
    func start(device requested: MicrophoneDevice, preferredUID: String? = nil) throws {
        stop()

        lock.lock()
        defer { lock.unlock() }

        self.preferredUID = preferredUID
        reportedLoss = false
        wanted.store(true, ordering: .relaxed)
        do {
            try open(device: requested)
        } catch {
            wanted.store(false, ordering: .relaxed)
            self.preferredUID = nil
            throw error
        }
        observe()
        // Opening a device takes 0.1 s or more, and the default can change
        // before the watch exists. Look once now that it does.
        rebuilds.async { [weak self] in self?.rebuild(after: .devices) }
    }

    /// Stops delivering. Safe to call when not started, and safe to call twice.
    func stop() {
        // Cleared before the lock so a rebuild that is part way through can see
        // the stop coming, and so a trigger that arrives while this waits does
        // no work at all.
        wanted.store(false, ordering: .relaxed)

        lock.lock()
        let watch = deviceWatch
        deviceWatch = nil
        preferredUID = nil
        reportedLoss = false
        close()
        lock.unlock()

        // The watch is dropped outside the lock, holding it alive until here on
        // purpose. Tearing down a listener can wait for the queue its block was
        // going to run on, and what is queued there takes this lock: doing it
        // above would be a deadlock between the thread that stopped the stream
        // and a device somebody unplugged at the same moment.
        withExtendedLifetime(watch) {}
    }

    // MARK: - Opening and closing, all under the lock

    /// Opens the device and turns what it gives into what the encoder wants.
    private func open(device requested: MicrophoneDevice) throws {
        let input = try MicrophoneInput(device: requested) { [weak self] in
            guard let self else { return }
            rebuilds.async { self.rebuild(after: .format) }
        }

        let plan = MicrophoneCapturePlan(inputRate: input.format.sampleRate,
                                         inputChannels: input.format.channelCount,
                                         outputRate: Double(configuration.sampleRate))
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Double(configuration.sampleRate),
                                         channels: AVAudioChannelCount(configuration.channelCount),
                                         interleaved: false),
              let tap = MicrophoneTap(plan: plan, target: target, ring: samples, wake: available) else {
            throw MicrophoneCaptureError.noConverter(from: input.format, toRate: configuration.sampleRate)
        }

        let armed = self.armed
        try input.start(channels: plan.downmixChannels) { buffer in
            guard armed.isArmed else { return }
            tap.receive(buffer)
        }
        self.input = input
        armed.arm()
    }

    /// Stops the device, leaving the device watch in place.
    private func close() {
        armed.disarm()
        input?.close()
        input = nil
    }

    // MARK: - Surviving a change

    /// What made a rebuild worth considering. Only used for the log line.
    private enum RebuildTrigger {
        case format
        case devices

        var described: String {
            switch self {
            case .format: "the input format changed"
            case .devices: "the input devices or the default one changed"
            }
        }
    }

    /// Starts watching the device list and the default input. That is how an
    /// unplugged microphone is noticed, how a preferred one takes back over when
    /// it returns, and how capture follows the default when none is preferred.
    /// The open device's format has its own listener in ``MicrophoneInput``.
    ///
    /// Dropped in ``stop()``, so a stream that ended cannot be woken by a
    /// device somebody plugged in afterwards.
    private func observe() {
        guard deviceWatch == nil else { return }
        deviceWatch = MicrophoneDeviceWatch(queue: rebuilds) { [weak self] in
            self?.rebuild(after: .devices)
        }
    }

    /// Reopens capture if the hardware no longer matches what is open.
    ///
    /// Runs on ``rebuilds``, never on an audio thread. Every exit leaves either
    /// a working microphone or none, and none is not an error the stream ever
    /// hears about.
    private func rebuild(after trigger: RebuildTrigger) {
        // Given up before the lock as well as under it, so a notification that
        // lands during a stop does not wait for it.
        guard wanted.load(ordering: .relaxed) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard wanted.load(ordering: .relaxed) else { return }

        let open = input.map {
            MicrophoneCaptureAction.OpenDevice(device: $0.device,
                                               format: $0.format,
                                               currentFormat: $0.currentFormat,
                                               isRunning: $0.isRunning)
        }
        let resolved: MicrophoneDevice
        switch MicrophoneCaptureAction(open: open,
                                       resolved: MicrophoneDevices.resolve(preferredUID: preferredUID)) {
        case .keep:
            return
        case .reportLoss:
            close()
            reportLoss("no input device is attached any more")
            return
        case let .reopen(device):
            resolved = device
        }

        close()
        do {
            try self.open(device: resolved)
        } catch {
            reportLoss(MicrophoneCaptureError.reason(for: error))
            return
        }

        reportedLoss = false
        ServalLog.event(.microphoneReconfigured, """
            Microphone capture restarted because \(trigger.described): \
            \(Self.describe(open?.device, open?.format)) became \
            \(Self.describe(input?.device, input?.format)).
            """)
    }

    /// One line, once, for a microphone that is gone for the rest of the
    /// stream. The stream itself is untouched: a microphone that cannot be
    /// reopened is a microphone that is off.
    private func reportLoss(_ why: String) {
        guard !reportedLoss else { return }
        reportedLoss = true
        ServalLog.failure(.microphoneLost, """
            The microphone stopped mid-stream and could not be reopened: \(why). \
            The stream is unaffected and nothing is being sent to the host; \
            reconnecting the device picks it up again.
            """)
    }

    private static func describe(_ device: MicrophoneDevice?, _ format: MicrophoneFormat?) -> String {
        guard let device, let format else { return "no microphone" }
        return "\(device.name) at \(Int(format.sampleRate)) Hz, \(format.channelCount) ch"
    }
}

// MARK: - The decision

/// What a hardware notification means for the microphone that is open.
///
/// Most mean nothing: the HAL posts a device-list change for output-only
/// devices too, and the unit reports its format for changes that leave it the
/// same. Kept apart from Core Audio so every case can be tested without a
/// device.
enum MicrophoneCaptureAction: Equatable {
    case keep
    case reopen(MicrophoneDevice)
    /// There is nothing to open.
    case reportLoss

    struct OpenDevice {
        let device: MicrophoneDevice
        /// What the device gave when it was opened, which is what the resampler
        /// was built for.
        let format: MicrophoneFormat
        /// What it gives now, or nil when it gives nothing.
        let currentFormat: MicrophoneFormat?
        let isRunning: Bool
    }

    /// `open` is nil when an earlier attempt to open a device failed, and
    /// `resolved` is what ``MicrophoneDevices/resolve(preferredUID:)`` picks now.
    init(open: OpenDevice?, resolved: MicrophoneDevice?) {
        guard let resolved else {
            self = .reportLoss
            return
        }
        // The ID as well as the UID: an interface unplugged and plugged back in
        // keeps its UID and gets a new ID, and the unit is still on the old one.
        if let open, open.isRunning,
           open.device.uid == resolved.uid, open.device.id == resolved.id,
           open.currentFormat == open.format {
            self = .keep
        } else {
            self = .reopen(resolved)
        }
    }
}

// MARK: - The arithmetic

/// The buffer sizes one input format implies.
///
/// Pure arithmetic, kept apart from the device so that every rate and channel
/// count Audio MIDI Setup can produce is checkable without opening a device.
/// Nothing here allocates or calls Core Audio.
struct MicrophoneCapturePlan: Equatable {
    /// How much audio goes through the scratch buffers at a time: 20 ms.
    ///
    /// The device decides how much one callback carries. A bigger one is worked
    /// through in chunks of this, which keeps the scratch a fixed size.
    ///
    /// A duration rather than a frame count because a fixed frame count is a
    /// different amount of time at every rate: 960 frames is 5 ms at 192 kHz
    /// and 120 ms at 8 kHz. The floor and ceiling below bound both ends.
    static let chunkDuration = 960.0 / 48_000.0
    static let minimumChunkFrames = 256
    static let maximumChunkFrames = 16_384
    /// Slack on the converted buffer, on top of the proportional count.
    ///
    /// Sized from a measurement rather than a guess, because the guess was
    /// wrong. AudioConverter does not always emit `frames * ratio` per pass:
    /// fed 7526-frame chunks at 88.2 kHz, where the proportional answer is
    /// 4096, it asked to write as many as 5963 frames in one pass, 1867 over.
    /// Every other rate from 8 kHz to 192 kHz asked for the proportional count
    /// exactly. A buffer that is too small does not fail loudly: the converter
    /// fills what it is given, keeps the rest, and the backlog inside it
    /// becomes mouth-to-ear latency that never comes back. 4096 frames is more
    /// than twice the worst measured overshoot and costs 16 KB.
    /// `MicrophoneCaptureTests.theResamplerKeepsUpAtEveryRateAndCallbackSize`
    /// runs the real converter at every rate and fails if any of them clamps.
    static let convertedSlackFrames = 4_096

    /// What the device reports, after the zero-rate case has been ruled out.
    let inputRate: Double
    let inputChannels: Int
    /// What the encoder needs, always 48 kHz mono in this build.
    let outputRate: Double
    /// The size of the downmix scratch.
    let chunkFrames: Int
    /// Frames the converted scratch has to hold for one chunk.
    let convertedFrames: Int

    init(inputRate: Double, inputChannels: Int, outputRate: Double) {
        // A device that reports nothing usable is caught before this, but a
        // plan that divides by zero would turn that mistake into a crash.
        let rate = inputRate > 0 ? inputRate : outputRate
        self.inputRate = rate
        self.inputChannels = max(1, inputChannels)
        self.outputRate = outputRate

        let wanted = Int((rate * Self.chunkDuration).rounded())
        self.chunkFrames = min(max(wanted, Self.minimumChunkFrames), Self.maximumChunkFrames)
        let ratio = outputRate / rate
        self.convertedFrames = Int((Double(chunkFrames) * ratio).rounded(.up)) + Self.convertedSlackFrames
    }

    /// False when the device already runs at the encoder's rate, which is the
    /// common case and the one worth not paying a resampler for.
    var needsRateConversion: Bool { inputRate != outputRate }

    /// How many of the device's channels are folded together, and what the sum
    /// is divided by.
    var downmixChannels: Int { Self.downmixChannels(of: inputChannels) }
    var downmixScale: Float { 1 / Float(downmixChannels) }

    /// Two channels are averaged; anything else takes channel 1 alone.
    ///
    /// A stereo microphone is two capsules of one instrument, so folding them
    /// down is what every other program does and losing one would throw away
    /// half the microphone.
    ///
    /// More than two channels is a different animal: an interface or an
    /// aggregate with eight or sixteen inputs has a microphone on one of them
    /// and silence, or something that is not a microphone, on the rest.
    /// Averaging sixteen inputs to find one microphone divides it by sixteen,
    /// which is 24 dB the user then has to find somewhere else. This is also
    /// what the code being replaced did, though not on purpose: measured with
    /// an eight-channel discrete layout carrying a different constant per
    /// channel, `AVAudioConverter` to mono returned channel 1's value rather
    /// than the mean of the eight. So a device with the microphone on input 1
    /// sounds exactly as it did before, and a device with it on input 2 is
    /// still silent, which is a channel picker's job rather than a downmix's.
    static func downmixChannels(of channels: Int) -> Int {
        channels == 2 ? 2 : 1
    }
}

// MARK: - The tap

/// What one open device's callback runs: downmix, resample, write to the ring.
///
/// Everything it needs is in one object, so reopening a device swaps the whole
/// set at once rather than mutating what a callback is reading.
final class MicrophoneTap: @unchecked Sendable {
    // @unchecked because MicrophoneResampler and AVAudioPCMBuffer are not
    // Sendable. What makes it safe is that exactly one thread ever calls
    // `receive`, the open device's I/O thread, and nothing else touches any of
    // it.

    let plan: MicrophoneCapturePlan
    /// nil when the device already runs at the encoder's rate, in which case
    /// ``mono`` is already what the ring wants.
    private let resampler: MicrophoneResampler?
    /// The downmix result, mono at the device's rate. Also the resampler's
    /// input when there is one.
    private let mono: AVAudioPCMBuffer
    private let ring: AudioRingBuffer
    private let wake: DispatchSemaphore

    init?(plan: MicrophoneCapturePlan,
          target: AVAudioFormat,
          ring: AudioRingBuffer,
          wake: DispatchSemaphore) {
        guard let monoInput = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: plan.inputRate,
                                            channels: 1,
                                            interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: monoInput,
                                          frameCapacity: AVAudioFrameCount(plan.chunkFrames))
        else { return nil }

        if plan.needsRateConversion {
            // Mono to mono, one rate to another. By the time it runs there is
            // no channel layout left for the converter to have an opinion about.
            guard let resampler = MicrophoneResampler(from: monoInput,
                                                      to: target,
                                                      capacity: AVAudioFrameCount(plan.convertedFrames))
            else { return nil }
            self.resampler = resampler
        } else {
            self.resampler = nil
        }

        self.plan = plan
        self.mono = mono
        self.ring = ring
        self.wake = wake
    }

    /// Turns one callback's buffer into mono at the encoder's rate and puts it
    /// in the ring. Called on the HAL I/O thread: no allocation, no lock, no
    /// logging.
    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let source = buffer.floatChannelData,
              let destination = mono.floatChannelData?[0] else { return }
        let chunk = Int(mono.frameCapacity)
        let total = Int(buffer.frameLength)
        guard buffer.format.channelCount > 0, chunk > 0, total > 0 else { return }

        // Read off the buffer rather than the plan: the plan describes what the
        // device said at open, and this is what actually arrived.
        let channels = MicrophoneCapturePlan.downmixChannels(of: Int(buffer.format.channelCount))
        let scale = 1 / Float(channels)

        // The device picks the callback size, so a buffer larger than the
        // scratch has to be handled rather than truncated. Chunking is what
        // makes the scratch a fixed allocation and the size of the callback
        // something this code does not have to be told.
        var offset = 0
        var delivered = false
        while offset < total {
            let frames = min(chunk, total - offset)
            Self.downmix(source,
                         channels: channels,
                         stride: buffer.stride,
                         from: offset,
                         frames: frames,
                         scale: scale,
                         into: destination)
            mono.frameLength = AVAudioFrameCount(frames)
            if deliver(frames: frames) { delivered = true }
            offset += frames
        }
        if delivered { wake.signal() }
    }

    /// Folds the first `channels` channels of `frames` frames into one, scaled
    /// by `scale`. See ``MicrophoneCapturePlan/downmixChannels(of:)`` for why
    /// that is two channels or one and never eight.
    ///
    /// `stride` is what makes this work for both buffer shapes: a
    /// de-interleaved buffer gives one pointer per channel and a stride of 1, an
    /// interleaved one gives pointers into a single block and a stride of the
    /// channel count. `AVAudioPCMBuffer` sets both up so the same indexing
    /// works, which is why the tap does not care which it was handed.
    static func downmix(_ source: UnsafePointer<UnsafeMutablePointer<Float>>,
                        channels: Int,
                        stride: Int,
                        from offset: Int,
                        frames: Int,
                        scale: Float,
                        into destination: UnsafeMutablePointer<Float>) {
        if channels == 1 {
            let channel = source[0]
            for frame in 0..<frames {
                destination[frame] = channel[(offset + frame) * stride]
            }
            return
        }
        for frame in 0..<frames {
            let index = (offset + frame) * stride
            var sum: Float = 0
            for channel in 0..<channels {
                sum += source[channel][index]
            }
            destination[frame] = sum * scale
        }
    }

    /// Puts the mono scratch in the ring, resampling on the way when the device
    /// is not already at the encoder's rate. Returns whether anything landed.
    private func deliver(frames: Int) -> Bool {
        guard let data = mono.floatChannelData?[0] else { return false }
        guard let resampler else {
            return ring.write(UnsafeBufferPointer(start: data, count: frames))
        }
        guard let converted = resampler.convert(data, frames: frames) else { return false }
        return ring.write(converted)
    }
}

/// Takes one mono stream from the device's rate to the encoder's.
///
/// This is AudioConverter's C interface because `AVAudioConverter` allocates
/// three times per call for its input block, and this runs in the input
/// callback. Both give the same samples: compared at eight rates from 8 to
/// 192 kHz in chunks of 128, 512 and 3840 frames, the difference was 0.
final class MicrophoneResampler {
    /// What the input callback has left to hand over in this pass.
    private struct Pending {
        var samples: UnsafeMutablePointer<Float>?
        var frames: UInt32
    }

    /// Ends a pass once its one chunk is used. Any error does that, and the
    /// converter keeps what it has already produced.
    private static let outOfInput: OSStatus = 1

    private let converter: AudioConverterRef
    private let output: AVAudioPCMBuffer
    private let pending: UnsafeMutablePointer<Pending>

    /// Frames ``convert(_:frames:)`` has room for. Filling it exactly means the
    /// converter wanted to write more.
    var capacity: Int { Int(output.frameCapacity) }

    init?(from source: AVAudioFormat, to target: AVAudioFormat, capacity: AVAudioFrameCount) {
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var converter: AudioConverterRef?
        guard AudioConverterNew(source.streamDescription, target.streamDescription, &converter) == noErr,
              let converter else { return nil }
        self.converter = converter
        self.output = output
        self.pending = .allocate(capacity: 1)
        pending.initialize(to: Pending(samples: nil, frames: 0))
    }

    deinit {
        AudioConverterDispose(converter)
        pending.deallocate()
    }

    /// Converts one chunk. The result is valid until the next call.
    func convert(_ samples: UnsafeMutablePointer<Float>, frames: Int) -> UnsafeBufferPointer<Float>? {
        pending.pointee = Pending(samples: samples, frames: UInt32(frames))
        output.frameLength = output.frameCapacity
        var produced = output.frameCapacity
        let status = AudioConverterFillComplexBuffer(converter, { _, packets, list, _, context in
            guard let pending = context?.assumingMemoryBound(to: Pending.self),
                  pending.pointee.frames > 0 else {
                packets.pointee = 0
                return MicrophoneResampler.outOfInput
            }
            list.pointee.mNumberBuffers = 1
            list.pointee.mBuffers.mNumberChannels = 1
            list.pointee.mBuffers.mData = UnsafeMutableRawPointer(pending.pointee.samples)
            list.pointee.mBuffers.mDataByteSize = pending.pointee.frames * UInt32(MemoryLayout<Float>.size)
            packets.pointee = pending.pointee.frames
            pending.pointee.frames = 0
            return noErr
        }, pending, &produced, output.mutableAudioBufferList, nil)
        guard status == noErr || status == Self.outOfInput, produced > 0,
              let data = output.floatChannelData?[0] else { return nil }
        return UnsafeBufferPointer(start: data, count: Int(produced))
    }
}

/// A shareable atomic flag.
///
/// `Atomic` is noncopyable, so it cannot be captured out of a stored property
/// into a closure. Boxing it in a class gives the input callback something it
/// can hold by reference without holding the capture object that owns it.
final class ArmedFlag: @unchecked Sendable {
    // @unchecked because the atomic is the synchronisation; there is nothing
    // else here for the compiler to reason about.
    private let value = Atomic<Bool>(false)

    var isArmed: Bool { value.load(ordering: .acquiring) }
    func arm() { value.store(true, ordering: .releasing) }
    func disarm() { value.store(false, ordering: .releasing) }
}

/// Why a microphone would not open.
enum MicrophoneCaptureError: Error {
    /// Core Audio refused to put the input unit on this device.
    case deviceUnavailable(name: String, status: OSStatus)
    /// The device reported a format with no channels or no rate, which is what
    /// a device that has gone away between enumeration and open looks like.
    case noInputFormat(name: String)
    /// No converter exists between what the hardware gives and what the
    /// encoder needs.
    case noConverter(from: MicrophoneFormat, toRate: Int)
    /// The input unit refused to be set up or started: the sandbox entitlement,
    /// a denied TCC grant, or a format it would not take.
    case wouldNotStart(status: OSStatus)

    /// One line naming which gate refused, for a log.
    var reason: String {
        switch self {
        case let .deviceUnavailable(name, status):
            "Core Audio would not select \(name) (status \(status))."
        case let .noInputFormat(name):
            "\(name) reported no usable input format; it may have been unplugged."
        case let .noConverter(from, rate):
            "No converter from \(Int(from.sampleRate)) Hz \(from.channelCount) ch to \(rate) Hz mono."
        case let .wouldNotStart(status):
            if status == kAudioUnitErr_FormatNotSupported {
                """
                The input unit would not start (status \(status)). It rejected the \
                device's format, which is a rate or channel mismatch rather than the \
                microphone permission.
                """
            } else {
                """
                The input unit would not start (status \(status)). This is usually \
                the microphone permission or the sandbox entitlement.
                """
            }
        }
    }

    /// The same line for anything at all, so a caller with a bare `Error` does
    /// not have to know which kind it has.
    static func reason(for error: any Error) -> String {
        (error as? MicrophoneCaptureError)?.reason ?? error.localizedDescription
    }
}

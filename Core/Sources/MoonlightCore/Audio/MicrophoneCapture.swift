import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Captures one microphone into a ring buffer, at the rate and channel count
/// the encoder wants.
///
/// ### Why this is not the renderer's engine
///
/// ``AudioEngineRenderer`` builds a private `AVAudioEngine` and deliberately
/// assigns it no device, which is what lets ``AudioOutputWorkgroup`` track the
/// system default output and stay correct when the user changes it mid-stream.
/// Pinning an input device on that engine would break the invariant, and merely
/// touching `engine.inputNode` instantiates the input HAL, fires the microphone
/// TCC prompt, and can make `engine.start()` throw, which the renderer treats as
/// a soft failure that leaves a silent stream. A second engine costs one more
/// I/O thread and leaves the entire playback path untouched.
///
/// ### No echo cancellation
///
/// Voice processing is off, and that is a decision rather than an omission; the
/// reasoning is beside the code that would have enabled it, in ``open(device:)``.
/// A Mac streaming through speakers can send game audio back to the host.
/// Headphones avoid it.
///
/// ### Any device, any configuration
///
/// The requirement is that every input device and every configuration reachable
/// through Audio MIDI Setup works with no setup: 44.1 through 192 kHz, one
/// channel or sixteen, and a device that changes rate or disappears while the
/// stream is running. Three pieces do that.
///
/// - ``MicrophoneCapturePlan`` turns whatever format the device reports into
///   buffer sizes, as pure arithmetic that can be checked for every rate
///   without opening anything.
/// - ``MicrophoneTap`` folds the channels down itself and leaves only the rate
///   change to `AVAudioConverter`. Doing the channels by hand is what makes the
///   result knowable: measured with an eight-channel discrete layout carrying a
///   different constant per channel, the converter's own idea of mono was
///   channel 1's value, and it never said so. Now the rule is written down and
///   ``MicrophoneCapturePlan/downmixChannels(of:)`` says what it is.
/// - The engine's `AVAudioEngineConfigurationChange` notification and the HAL's
///   device-list change both land in ``rebuild(after:)``, which reopens capture
///   against the new format. Without it, changing a device's rate in Audio MIDI
///   Setup left the tap installed against a format the hardware no longer had
///   and capture went silent until the next stream.
///
/// ### Threading
///
/// The tap runs on a HAL I/O thread. It does the cheapest thing that works,
/// downmix and copy, and nothing else: no encode, no logging, no allocation,
/// no lock. Whoever drains ``samples`` does the expensive part. Start, stop and
/// rebuild take ``lock``; the tap never does.
final class MicrophoneCapture: @unchecked Sendable {
    // @unchecked because AVAudioEngine and the tap objects are not Sendable and
    // are touched from the setup path and the tap. Two rules make it safe. The
    // armed flag: the tap does nothing at all unless armed, and armed is
    // cleared before anything is torn down. And the lock: everything that
    // opens or closes the engine holds it, so a rebuild arriving from a HAL
    // notification cannot interleave with a stop from the main thread.

    /// Where converted samples land. The tap produces, the encode thread
    /// consumes, which is exactly the one-writer/one-reader contract the ring
    /// is built for, with the roles the opposite way round from playback.
    let samples: AudioRingBuffer

    /// Signalled whenever the tap has written, so the consumer can sleep
    /// instead of polling. Counting, so a burst of two tap calls between two
    /// drains does not lose one.
    let available = DispatchSemaphore(value: 0)

    /// False until the engine is running and cleared before it stops.
    ///
    /// This is the barrier the playback path does not need. There, the C core
    /// creates its audio thread after `start()` returns and joins it before
    /// `cleanup()`, so the lifetime is ordered for free. Core Audio makes no
    /// such promise about a tap: the HAL can call it once more while the engine
    /// is stopping. The flag plus a ring that outlives the engine is what makes
    /// that call harmless instead of a use-after-free.
    ///
    /// A reference type rather than a bare `Atomic` because the tap closure has
    /// to share it and `Atomic` is noncopyable, so it cannot be captured out of
    /// a stored property. Sharing the box is what keeps `self` out of the
    /// closure, which is what lets `deinit` run at all.
    private let armed = ArmedFlag()

    private let configuration: OpusEncoderConfiguration
    private let engine = AVAudioEngine()
    private var tapped = false

    /// Serialises start, stop and rebuild against each other. Never taken on
    /// the tap thread, which touches nothing this guards: the tap holds its own
    /// ``MicrophoneTap`` and the ring, both of which outlive it.
    private let lock = NSLock()

    /// Where a rebuild runs. Both triggers arrive somewhere a several-
    /// millisecond engine restart does not belong (the notification is posted
    /// from AVFoundation's own thread, the device-list change from the HAL's),
    /// and a serial queue also stops two triggers from rebuilding at once when
    /// an unplug fires both.
    private let rebuilds = DispatchQueue(label: "com.rootbloader.serval.microphone.rebuild",
                                         qos: .userInitiated)
    private var configurationObserver: (any NSObjectProtocol)?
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

    /// The device actually opened, which may not be the one asked for when a
    /// preferred microphone has been unplugged.
    private(set) var device: MicrophoneDevice?
    /// What that device reported, kept for the line a rebuild writes.
    private var format: AVAudioFormat?

    /// The open device's own rate and channel count, or nil when nothing is
    /// open. This is the number worth having in the start line: everything
    /// downstream is 48 kHz mono whatever the device does, so without it a log
    /// from a 44.1 kHz interface and one from a 48 kHz headset read the same.
    var hardware: String? {
        lock.lock()
        defer { lock.unlock() }
        guard let format else { return nil }
        return "\(Int(format.sampleRate)) Hz, \(format.channelCount) ch"
    }

    init(configuration: OpusEncoderConfiguration = .microphone) {
        self.configuration = configuration
        // Room for half a second. The consumer wakes per tap and drains whole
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
    }

    /// Stops delivering. Safe to call when not started, and safe to call twice.
    func stop() {
        // Cleared before the lock so a rebuild that is part way through can see
        // the stop coming, and so a trigger that arrives while this waits does
        // no work at all.
        wanted.store(false, ordering: .relaxed)

        lock.lock()
        let observer = configurationObserver
        let watch = deviceWatch
        configurationObserver = nil
        deviceWatch = nil
        preferredUID = nil
        reportedLoss = false
        close()
        lock.unlock()

        // Both observers are dropped outside the lock, holding them alive until
        // here on purpose. Tearing down a listener can wait for the queue its
        // block was going to run on, and what is queued there takes this lock:
        // doing it above would be a deadlock between the thread that stopped
        // the stream and a device somebody unplugged at the same moment.
        if let observer { NotificationCenter.default.removeObserver(observer) }
        withExtendedLifetime(watch) {}
    }

    // MARK: - Opening and closing, all under the lock

    /// Pins the device, reads what it gives, and installs a tap that turns it
    /// into what the encoder wants.
    private func open(device requested: MicrophoneDevice) throws {
        let input = engine.inputNode

        // Pin the device before anything reads a format off the node. This is
        // the input side of what set_sink does on the host: the unit otherwise
        // follows the system default, and a user who picked a specific
        // interface means that one.
        try input.withAudioUnit { unit in
            guard let unit else { return }
            var deviceID = requested.id
            let status = AudioUnitSetProperty(unit,
                                              kAudioOutputUnitProperty_CurrentDevice,
                                              kAudioUnitScope_Global,
                                              0,
                                              &deviceID,
                                              UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else {
                throw MicrophoneCaptureError.deviceUnavailable(name: requested.name, status: status)
            }
            Self.matchClientRate(of: unit)
        }

        // Voice processing is deliberately NOT enabled here.
        //
        // `setVoiceProcessingEnabled(true)` turns the input node into a
        // VoiceProcessingIO unit, which is one audio unit spanning capture and
        // playback. That has two consequences this path cannot satisfy. With
        // the engine's output half unconfigured the unit runs but delivers
        // almost nothing: measured at four tap callbacks in sixteen seconds,
        // every sample zero. Configuring the output half does not rescue it
        // either, because a single unit cannot have its input pinned to one
        // device and its output on another, and `engine.start()` then fails
        // with -10875, kAudioUnitErr_FailedInitialization. Honouring a device
        // picker and running voice processing are mutually exclusive unless
        // both ends are put on one aggregate device, which is a much larger
        // change than the echo cancellation is worth.
        //
        // So: plain HAL input capture, which honours the chosen device and
        // works.
        // Read after the device is pinned, never before: this is the new
        // device's format, and on the rebuild path it is the whole point.
        let deviceFormat = input.outputFormat(forBus: 0)
        // A device that went away between enumeration and open reports zero of
        // both. Installing a tap with that format is not a soft failure: it
        // throws an Objective-C exception from inside AVAudioEngine, which
        // Swift cannot catch, so this guard is the only thing between an
        // unplugged interface and a dead app.
        guard deviceFormat.sampleRate > 0, deviceFormat.channelCount > 0 else {
            throw MicrophoneCaptureError.noInputFormat(name: requested.name)
        }

        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Double(configuration.sampleRate),
                                         channels: AVAudioChannelCount(configuration.channelCount),
                                         interleaved: false) else {
            throw MicrophoneCaptureError.noInputFormat(name: requested.name)
        }

        let plan = MicrophoneCapturePlan(inputRate: deviceFormat.sampleRate,
                                         inputChannels: Int(deviceFormat.channelCount),
                                         outputRate: target.sampleRate)
        guard let tap = MicrophoneTap(plan: plan, target: target, ring: samples, wake: available) else {
            throw MicrophoneCaptureError.noConverter(from: deviceFormat, to: target)
        }

        let armed = self.armed
        // `format: nil`, not `deviceFormat`, and the difference is the app
        // staying alive. Handing `installTap` a format makes AVAudioEngine
        // compare it against what the hardware has at that instant and raise an
        // Objective-C exception when they differ, which Swift cannot catch. The
        // two are read at different moments and the hardware moves between
        // them: opening the microphone on a Bluetooth headset switches it to
        // the voice profile, which can take it from 48 kHz to 24 kHz between
        // the read above and this call. AVFAudio then logs "Format mismatch:
        // input hw 24000 Hz, client format 48000 Hz" and the app aborts on
        // 'Failed to create tap due to format mismatch'. nil means the engine
        // reads the bus format itself, inside its own lock, so there is no
        // window to lose.
        do {
            try input.__installTap(onBus: 0,
                                   bufferSize: AVAudioFrameCount(plan.tapFrames),
                                   format: nil,
                                   error: ()) { buffer, _ in
                // The one branch that makes a late tap harmless.
                guard armed.isArmed else { return }
                tap.receive(buffer)
            }
        } catch {
            throw MicrophoneCaptureError.engineWouldNotStart(underlying: error)
        }
        tapped = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            tapped = false
            throw MicrophoneCaptureError.engineWouldNotStart(underlying: error)
        }

        device = requested
        // The format the plan was built for, not whatever the node reports now.
        // This is what ``rebuild(after:)`` compares against, so recording the
        // newer one would make the rebuild that fixes a stale plan look
        // unnecessary and leave the tap converting at the wrong rate.
        format = deviceFormat
        armed.arm()

        // The hardware can move while this function runs, and on the `start`
        // path the observer that would notice is not installed until this
        // returns. Compare once and queue a rebuild when it has: without it a
        // headset that changed profile during open captures nothing for the
        // rest of the stream, because nothing else ever looks again. The rate
        // is read off the hardware side: the client side keeps whatever
        // ``matchClientRate(of:)`` set, so it cannot show the hardware moving.
        if input.inputFormat(forBus: 0).sampleRate != deviceFormat.sampleRate
            || input.outputFormat(forBus: 0).channelCount != deviceFormat.channelCount {
            rebuilds.async { [weak self] in self?.rebuild(after: .configuration) }
        }
    }

    /// Stops the engine and drops the tap, leaving the observers in place.
    private func close() {
        // Disarm first, so any tap the HAL is part-way through returns without
        // touching the converter or the ring, then tear down.
        armed.disarm()
        if engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
        device = nil
        format = nil
    }

    /// Sets the rate the input unit hands the engine to the rate the device
    /// runs at, so the only rate change on the way in is ``MicrophoneTap``'s.
    ///
    /// Pinning a device moves the unit's hardware side and leaves its client
    /// side where it was. The unit is born on the system default aggregate,
    /// which runs at the output device's rate, and AVAudioEngine will not
    /// initialise an input node whose two sides disagree on rate. Measured with
    /// USB-C EarPods, whose microphone runs at 44.1 kHz while their output runs
    /// at 48 kHz: after pinning, hardware 44.1 kHz and client 48 kHz, and every
    /// start failed in `InitializeActiveNodesInInputChain` with -10868,
    /// kAudioUnitErr_FormatNotSupported. A 48 kHz microphone opens either way,
    /// so the failure looks like a permission fault.
    ///
    /// Only the rate is touched. A two-channel device under a one-channel
    /// client initialises fine, and the tap folds channels down itself.
    ///
    /// A device with no rate yet is left alone, so the zero-format guard in
    /// ``open(device:)`` still reports it. A refusal here is not thrown either:
    /// the engine then refuses to start, and that is the error worth logging.
    private static func matchClientRate(of unit: AudioUnit) {
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var hardware = AudioStreamBasicDescription()
        var client = AudioStreamBasicDescription()
        var hardwareSize = size
        var clientSize = size
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                   kAudioUnitScope_Input, 1, &hardware, &hardwareSize) == noErr,
              AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                   kAudioUnitScope_Output, 1, &client, &clientSize) == noErr,
              hardware.mSampleRate > 0,
              client.mSampleRate != hardware.mSampleRate else { return }
        client.mSampleRate = hardware.mSampleRate
        _ = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                 kAudioUnitScope_Output, 1, &client, size)
    }

    // MARK: - Surviving a change

    /// What made a rebuild worth considering. Only used for the log line.
    private enum RebuildTrigger {
        case configuration
        case deviceList

        var described: String {
            switch self {
            case .configuration: "the input format changed"
            case .deviceList: "the set of input devices changed"
            }
        }
    }

    /// Starts watching for the two things that invalidate an open capture.
    ///
    /// Both are installed only while capture is meant to be running, and both
    /// are dropped in ``stop()``, so a stream that ended cannot be woken by a
    /// device somebody plugged in afterwards.
    private func observe() {
        if configurationObserver == nil {
            // `queue: nil` means the block runs on whichever thread posted, so
            // it hands the work straight to the rebuild queue rather than doing
            // an engine restart on AVFoundation's thread.
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                rebuilds.async { self.rebuild(after: .configuration) }
            }
        }
        if deviceWatch == nil {
            deviceWatch = MicrophoneDeviceWatch(queue: rebuilds) { [weak self] in
                self?.deviceListChanged()
            }
        }
    }

    /// A device appeared or disappeared.
    ///
    /// Most of these are nothing to do with the microphone: the HAL posts one
    /// for every device, including output-only ones, so the common answer is to
    /// do nothing. A rebuild is worth it in exactly two cases: capture is off
    /// and there is now something to open, or capture is running on a device
    /// that is no longer what ``MicrophoneDevices/resolve(preferredUID:)``
    /// would choose, which is how a preferred interface that was unplugged
    /// takes back over when it is plugged in again.
    private func deviceListChanged() {
        guard wanted.load(ordering: .relaxed) else { return }

        lock.lock()
        let resolved = MicrophoneDevices.resolve(preferredUID: preferredUID)
        let running = armed.isArmed
        let current = device?.uid
        lock.unlock()

        // The nil case has to reach rebuild rather than being filtered out
        // here. Every input device going away is exactly the event worth
        // reporting, and rebuild is what logs it and leaves the mic off; an
        // early return here meant the last microphone could be unplugged in
        // silence.
        guard resolved == nil || !running || resolved?.uid != current else { return }
        rebuild(after: .deviceList)
    }

    /// Reopens capture against whatever the hardware looks like now.
    ///
    /// Runs on ``rebuilds``, never on an audio thread. Every exit leaves either
    /// a working microphone or none, and none is not an error the stream ever
    /// hears about.
    private func rebuild(after trigger: RebuildTrigger) {
        lock.lock()
        defer { lock.unlock() }

        guard wanted.load(ordering: .relaxed) else { return }

        let resolved = MicrophoneDevices.resolve(preferredUID: preferredUID)
        // The engine posts a configuration change for its own reasons as well
        // as the hardware's, including once around its first start. Rebuilding
        // on one of those would drop audio and write a line saying a device
        // moved to itself, so compare first and only act on a real difference.
        if armed.isArmed, engine.isRunning, resolved?.uid == device?.uid {
            let now = engine.inputNode.outputFormat(forBus: 0)
            if now.sampleRate == format?.sampleRate, now.channelCount == format?.channelCount {
                return
            }
        }

        let wasDevice = device
        let wasFormat = format
        close()

        guard let resolved else {
            reportLoss("no input device is attached any more")
            return
        }
        do {
            try open(device: resolved)
        } catch {
            reportLoss(MicrophoneCaptureError.reason(for: error))
            return
        }

        reportedLoss = false
        ServalLog.event(.microphoneReconfigured, """
            Microphone capture restarted because \(trigger.described): \
            \(Self.describe(wasDevice, wasFormat)) became \(Self.describe(device, format)).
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

    private static func describe(_ device: MicrophoneDevice?, _ format: AVAudioFormat?) -> String {
        guard let device else { return "no microphone" }
        guard let format else { return device.name }
        return "\(device.name) at \(Int(format.sampleRate)) Hz, \(format.channelCount) ch"
    }
}

// MARK: - The arithmetic

/// The buffer sizes one input format implies.
///
/// Pure arithmetic, kept apart from the engine so that every rate and channel
/// count Audio MIDI Setup can produce is checkable without opening a device.
/// Nothing here allocates or calls Core Audio.
struct MicrophoneCapturePlan: Equatable {
    /// How much audio one tap callback should carry: one Opus packet, 20 ms.
    ///
    /// This was 4096 frames, 85.3 ms at 48 kHz, and that turned a steady voice
    /// stream into bursts. The tap handed over 85 ms at a time, `drain` encoded
    /// every whole 960-frame block it found in one pass, and the host received
    /// four or five packets at once and then nothing for 85 ms. Measured on the
    /// host: a queue peaking at 4, a render buffer whose depth was an 85 ms
    /// sawtooth, 11 starvations in the troughs with the network reporting
    /// nothing late, and 52 whole packets discarded when a burst tail would not
    /// fit. The audible result was speech cutting out several times a minute.
    ///
    /// Matching the packet is what makes delivery paced by construction rather
    /// than by anything downstream having to smooth it out. One callback
    /// produces exactly one packet, fifty times a second.
    ///
    /// A duration rather than a frame count because a fixed frame count is a
    /// different amount of time at every rate: 960 frames is 5 ms at 192 kHz
    /// and 120 ms at 8 kHz. The floor and ceiling below bound both ends.
    static let tapDuration = 960.0 / 48_000.0
    /// Floor and ceiling on that. The floor keeps a very low rate from asking
    /// for callbacks so small the overhead dominates; the ceiling keeps a very
    /// high one from asking for a buffer the engine has to think about.
    /// 256 rather than 512. With a packet-sized tap the floor only binds at
    /// very low rates, and 512 frames at 8 kHz is 64 ms in one callback, which
    /// is the burst this change exists to remove.
    static let minimumTapFrames = 256
    static let maximumTapFrames = 16_384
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
    /// Frames asked of `installTap`, and the size of the downmix scratch. The
    /// engine may hand over more than it was asked for, which is why the tap
    /// works in chunks of this rather than assuming it.
    let tapFrames: Int
    /// Frames the converted scratch has to hold for one chunk.
    let convertedFrames: Int

    init(inputRate: Double, inputChannels: Int, outputRate: Double) {
        // A device that reports nothing usable is caught before this, but a
        // plan that divides by zero would turn that mistake into a crash.
        let rate = inputRate > 0 ? inputRate : outputRate
        self.inputRate = rate
        self.inputChannels = max(1, inputChannels)
        self.outputRate = outputRate

        let wanted = Int((rate * Self.tapDuration).rounded())
        self.tapFrames = min(max(wanted, Self.minimumTapFrames), Self.maximumTapFrames)
        let ratio = outputRate / rate
        self.convertedFrames = Int((Double(tapFrames) * ratio).rounded(.up)) + Self.convertedSlackFrames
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

/// Everything one armed tap needs, in one object.
///
/// Bundled so a rebuild swaps the whole set at once: installing a new tap hands
/// the new closure a new object rather than mutating what a running tap is
/// reading, and the old closure keeps the old buffers alive for as long as it
/// exists.
final class MicrophoneTap: @unchecked Sendable {
    // @unchecked because MicrophoneResampler and AVAudioPCMBuffer are not
    // Sendable. What makes it safe is that exactly one thread ever calls
    // `receive`, the HAL I/O thread this was installed on, and nothing else
    // touches any of it.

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
                                          frameCapacity: AVAudioFrameCount(plan.tapFrames))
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

    /// Turns one tap buffer into mono at the encoder's rate and puts it in the
    /// ring. Called on the HAL I/O thread: no allocation, no lock, no logging.
    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let source = buffer.floatChannelData,
              let destination = mono.floatChannelData?[0] else { return }
        let chunk = Int(mono.frameCapacity)
        let total = Int(buffer.frameLength)
        guard buffer.format.channelCount > 0, chunk > 0, total > 0 else { return }
        // The mono scratch and the converter were built for the plan's rate.
        // A buffer at another rate means the hardware moved after this tap was
        // installed, which `format: nil` now allows to happen quietly instead
        // of raising. Dropping it costs one 20 ms callback; treating 24 kHz as
        // 48 kHz would send the host chipmunks until the rebuild lands.
        guard buffer.format.sampleRate == plan.inputRate else { return }

        // Read off the buffer rather than the plan: the plan describes what the
        // device said at open, and this is what actually arrived.
        let channels = MicrophoneCapturePlan.downmixChannels(of: Int(buffer.format.channelCount))
        let scale = 1 / Float(channels)

        // `installTap` treats its buffer size as a request, so a buffer larger
        // than the plan is legal and has to be handled rather than truncated.
        // Chunking is what makes the scratch a fixed allocation and the size of
        // the callback something this code does not have to be told.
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
/// into a closure. Boxing it in a class gives the tap something it can hold by
/// reference without holding the capture object, which is what keeps the
/// closure from retaining the engine that owns it.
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
    case noConverter(from: AVAudioFormat, to: AVAudioFormat)
    /// The engine itself refused to start: the sandbox entitlement, a denied
    /// TCC grant, or a format the input unit would not take.
    case engineWouldNotStart(underlying: any Error)

    /// One line naming which gate refused, for a log.
    var reason: String {
        switch self {
        case let .deviceUnavailable(name, status):
            "Core Audio would not select \(name) (status \(status))."
        case let .noInputFormat(name):
            "\(name) reported no usable input format; it may have been unplugged."
        case let .noConverter(from, to):
            """
            No converter from \(Int(from.sampleRate)) Hz \(from.channelCount) ch to \
            \(Int(to.sampleRate)) Hz \(to.channelCount) ch.
            """
        case let .engineWouldNotStart(underlying):
            if (underlying as NSError).code == Int(kAudioUnitErr_FormatNotSupported) {
                """
                The audio engine would not start: \(underlying.localizedDescription). \
                The input unit rejected the device's format, which is a rate or \
                channel mismatch rather than the microphone permission.
                """
            } else {
                """
                The audio engine would not start: \(underlying.localizedDescription). \
                This is usually the microphone permission or the sandbox entitlement.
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

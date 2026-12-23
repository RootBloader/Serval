import AVFoundation
import Synchronization

/// Stereo Opus from the C core to the speakers.
///
/// The path is short on purpose: the core hands over one encoded packet, this
/// decodes it into interleaved float, and drops the result in a fixed ring
/// buffer that `AVAudioEngine`'s render thread drains. Nothing queues without
/// bound, nothing copies twice, and nothing waits.
///
/// ### The rule this type is built around
///
/// ``play(sample:)`` is called synchronously on a thread the C core owns, once
/// per packet, which for a default Sunshine stream is every 5 ms. On that
/// thread it **must not block, must not `await`, must not hop to an actor, must
/// not allocate, and must not take a lock that the render thread also takes
/// unless that lock is real-time safe.** Any one of those turns a missed
/// deadline into an audible gap, and an actor hop would outlive the sample
/// buffer besides, which belongs to the core and dies when the call returns.
///
/// What ``play(sample:)`` does instead: joins the output device's workgroup,
/// calls the decoder into a buffer allocated during setup, copies the result
/// into the ring, leaves the workgroup. No allocation, no lock, no waiting.
///
/// ### Which thread touches what
///
/// - `setup`, `start`, `stop` and `cleanup` run on the core's connection
///   thread, in that order. The core creates its audio decoder thread only
///   after `start` returns and joins it before calling `cleanup`. That ordering
///   is what makes the play-path fields below safe without a lock: every write
///   to them happens before the decoder thread exists, and `cleanup` happens
///   after it is gone.
/// - `play` runs on the core's audio decoder thread and touches only those
///   fields.
/// - The render block runs on Core Audio's render thread and touches only the
///   ring buffer, which is lock-free.
/// - ``playedFrames``, ``droppedPackets`` and ``bufferDepth`` are read from
///   wherever a HUD lives. They go through a mutex that `play` never takes, so
///   reading them cannot stall a decode.
///
/// ### The workgroup
///
/// Decoding is work on the output device's deadline, so the thread doing it
/// should be scheduled alongside the render thread rather than given a QoS
/// guessed by hand. `os_workgroup_join` says exactly that; see
/// ``AudioOutputWorkgroup`` for how the handle is obtained. It joins and leaves
/// around each decode rather than once for the thread's lifetime, because the
/// thread belongs to the C core: there is no hook on its exit,
/// `os_workgroup_leave` only works on the calling thread, and a thread that
/// exits while still joined is undefined behaviour. Both calls are documented
/// real-time safe, and the thread is a member for exactly the span it is doing
/// deadline work.
///
/// ### Surround
///
/// 5.1 and 7.1 arrive as several coupled Opus streams and need a multistream
/// decoder, which Core Audio does not provide. The default decoder factory
/// routes stereo to ``CoreAudioOpusDecoder`` and surround to
/// ``MultistreamOpusDecoder`` (libopus), so the stereo path is unchanged and
/// the surround path is the only one that touches the vendored codec. The rest
/// of this type is channel-count generic: the ring, the scratch buffer and the
/// output format are all sized from the negotiated channel count.
public final class AudioEngineRenderer: AudioRenderer, @unchecked Sendable {
    // @unchecked because the play-path state below sits outside the mutex on
    // purpose, for the ordering reason above, and because
    // UnsafeMutableBufferPointer is not Sendable. The compiler cannot see the C
    // core's call ordering; the comments here are the proof it relies on.

    /// How much audio the ring can hold, as a multiple of the host's packet
    /// duration. Eight 5 ms packets is 40 ms of slack, enough to ride out a
    /// scheduling hiccup on either side. It is a ceiling, not a target: the
    /// depth settles wherever the producer's rate and the consumer's meet, and
    /// those are both the stream's sample rate.
    private static let bufferedPackets = 8

    /// Seconds to wait before each retry of a rebuild that would not start.
    private static let rebuildRetryDelays: [Double] = [0.5, 1, 2]

    /// A floor for hosts that send unusually short packets. Core Audio asks for
    /// around 512 frames per pull, so a ring smaller than a few of those would
    /// underrun on the first pull that arrived early.
    private static let minimumBufferedFrames = 4096

    // MARK: - Play-path state

    // Written in setup() and start(), read in play(). Never behind a lock.
    private var decoder: (any OpusDecoding)?
    private var ring: AudioRingBuffer?
    private var scratch: UnsafeMutableBufferPointer<Float>?
    private var channelCount = 0
    private var sampleRate = 0
    private var workgroup: os_workgroup_t?

    // MARK: - Control-path state

    private struct Control {
        var engine: AVAudioEngine?
        var source: AVAudioSourceNode?
        /// What the decoder produces and the render block hands back, which is
        /// interleaved because that is what an Opus decoder writes.
        var format: AVAudioFormat?
        /// The same ring the play path holds. Kept here so the counters can be
        /// read without reaching into a play-path field.
        var ring: AudioRingBuffer?
        /// The render block's own state, kept for the same reason: the cushion
        /// it is holding is worth reporting and the render thread owns it.
        var renderState: RenderState?
        /// Whether playback is meant to be running. A configuration change that
        /// lands between `stop` and `cleanup` must not restart a stream that is
        /// on its way out, and a rebuild already in flight when they run checks
        /// this again before it publishes its engine and after it starts it.
        var running = false
        /// What the output device was clocked at when the graph was last built,
        /// so a rebuild can name both sides of the change.
        var deviceRate: Double?
    }

    /// Guards the engine and the counter handle. `play` never takes it, so a
    /// HUD read can never stall a decode.
    private let control = Mutex(Control())

    /// Where a rebuild runs. The configuration-change notification is posted on
    /// AVFoundation's own thread, which is no place to stop an engine and build
    /// another, and a serial queue keeps two changes arriving together from
    /// building two graphs at once.
    private let rebuilds = DispatchQueue(label: "com.rootbloader.serval.audio.rebuild",
                                         qos: .userInitiated)

    /// The `AVAudioEngineConfigurationChange` observer for the current engine,
    /// one per engine, dropped when that engine is replaced or cleaned up.
    ///
    /// Deliberately not inside ``Control``. The observer's block captures `self`
    /// to reach ``rebuild(attempt:)``, and storing a value that references
    /// `self` into a `Mutex` merges the two regions, so the compiler can no
    /// longer prove the protected state is disconnected and rejects every
    /// method that hands anything back out. An `NSLock` carries no such
    /// requirement, and this is the same shape ``MicrophoneCapture`` uses for
    /// the same notification.
    private let observerLock = NSLock()
    private var configurationObserver: (any NSObjectProtocol)?

    /// Installs `observer` and returns whatever it displaced.
    private func swapObserver(_ observer: (any NSObjectProtocol)?) -> (any NSObjectProtocol)? {
        observerLock.lock()
        defer { observerLock.unlock() }
        let previous = configurationObserver
        configurationObserver = observer
        return previous
    }
    private let makeDecoder: (OpusStreamConfiguration) throws -> any OpusDecoding

    /// Builds a renderer that decodes stereo through ``CoreAudioOpusDecoder``
    /// and surround through ``MultistreamOpusDecoder``.
    ///
    /// The split is by stream shape, not by the negotiated ``AudioConfiguration``
    /// case: a single Opus stream of one or two channels is what Core Audio can
    /// decode, and that is exactly the stereo the host sends. Anything wider
    /// arrives as several coupled streams and goes to libopus. Keeping stereo on
    /// Core Audio leaves that path byte-for-byte as it was before surround.
    public convenience init() {
        self.init(makeDecoder: { configuration in
            if configuration.streams <= 1 && configuration.channelCount <= 2 {
                try CoreAudioOpusDecoder(configuration: configuration)
            } else {
                try MultistreamOpusDecoder(configuration: configuration)
            }
        })
    }

    /// Builds a renderer with a decoder of the caller's choosing, which is how
    /// surround will arrive and how the tests avoid depending on a codec.
    init(makeDecoder: @escaping (OpusStreamConfiguration) throws -> any OpusDecoding) {
        self.makeDecoder = makeDecoder
    }

    deinit {
        scratch?.deallocate()
    }

    // MARK: - Lifecycle

    /// Builds the decoder and the buffers. Everything the hot path will ever
    /// allocate is allocated here.
    ///
    /// The `AVAudioEngine` is deliberately not built until ``start()``: setup
    /// runs during connection establishment and has no reason to touch audio
    /// hardware yet, and keeping it out of here means the decode path can be
    /// exercised on a machine with no output device.
    public func setup(configuration: AudioConfiguration, opus: OpusStreamConfiguration) -> Bool {
        guard opus.channelCount > 0, opus.samplesPerFrame > 0, opus.sampleRate > 0 else {
            ServalLog.failure(.audioConfigurationUnplayable, """
                The host's Opus configuration is not playable: \
                \(opus.channelCount) channels, \
                \(opus.samplesPerFrame) samples per packet at \
                \(opus.sampleRate) Hz.
                """)
            return false
        }

        // Interleaved float, matching what the decoder writes and what the ring
        // holds, so the samples are copied exactly once between the two.
        guard let format = Self.outputFormat(channelCount: opus.channelCount,
                                             sampleRate: Double(opus.sampleRate)) else {
            ServalLog.failure(.audioLayoutRejected, """
                Core Audio has no format for \(opus.channelCount) channels \
                at \(opus.sampleRate) Hz.
                """)
            return false
        }

        let decoder: any OpusDecoding
        do {
            decoder = try makeDecoder(opus)
        } catch {
            ServalLog.failure(.audioDecoderUnavailable, "No Opus decoder for this stream: \(String(describing: error))")
            return false
        }

        let channels = opus.channelCount
        let capacityFrames = max(opus.samplesPerFrame * Self.bufferedPackets,
                                 Self.minimumBufferedFrames)
        let ring = AudioRingBuffer(capacity: capacityFrames * channels, channelCount: channels)
        let scratch = UnsafeMutableBufferPointer<Float>.allocate(
            capacity: opus.samplesPerFrame * channels)
        scratch.initialize(repeating: 0)

        self.scratch?.deallocate()
        self.decoder = decoder
        self.ring = ring
        self.scratch = scratch
        self.channelCount = channels
        self.sampleRate = opus.sampleRate
        control.withLock { control in
            control.format = format
            control.ring = ring
        }
        return true
    }

    /// Builds the graph, starts it, and picks up the workgroup the decode
    /// thread will join. Samples start arriving after this returns.
    public func start() {
        guard let ring, let format = control.withLock({ $0.format }) else { return }
        guard let deviceRate = buildGraph(format: format, ring: ring, rebuilding: false) else { return }

        // Written here, before the core creates the thread that reads it, and
        // never again. A rebuild runs while that thread is alive, and this is a
        // play-path field with no lock around it, so writing it from the rebuild
        // queue would be a data race on the one path that must not have one. The
        // cost of leaving it is that after an output device changes the decode
        // thread joins the old device's workgroup, which is a scheduling hint
        // that no longer matches; `__os_workgroup_join` failing is already
        // handled and decoding continues either way.
        workgroup = AudioOutputWorkgroup.current()

        // One line, on the control path, that makes the end-to-end format
        // negotiation readable from the log without a debugger. It confirms
        // the Opus content rate, what the engine's source node runs, and what
        // the output device is actually clocked at: a resample between 48 kHz
        // content and a 44.1 kHz device is normal, a mismatch nobody resamples
        // is the fault. The output node's format is the device's real rate,
        // which is not always the content's.
        ServalLog.event(.audioRouteSettled, """
            Audio format: content \(self.channelCount) ch at \
            \(self.sampleRate) Hz, source node \
            \(format.sampleRate) Hz, output device \
            \(deviceRate) Hz.
            """)
    }

    /// Builds a fresh engine around `ring`, starts it, and returns the rate the
    /// output device settled on. Nil means it would not start, or, when
    /// `rebuilding`, that the stream ended while it was being built.
    ///
    /// Shared by ``start()`` and ``rebuild(attempt:)`` so a stream that recovers
    /// from a device change gets exactly the graph a stream that started on that
    /// device would have had, cushion and all, rather than a second construction
    /// that drifts from the first.
    ///
    /// `rebuilding` is true on the ``rebuilds`` queue, which can overlap
    /// ``stop()`` and ``cleanup()`` on the core's thread. A rebuild must never
    /// set ``Control/running``, only honour it: the engine takes hundreds of
    /// milliseconds to start, and a rebuild that finished after `cleanup()` used
    /// to write `running = true` again and leave an engine playing silence, with
    /// its observer installed, until the next stream replaced it.
    private func buildGraph(format: AVAudioFormat, ring: AudioRingBuffer, rebuilding: Bool) -> Double? {
        // Built outside the lock. Connecting a node is not quick, and an
        // AVAudioEngine that dislikes its arguments raises an Objective-C
        // exception rather than returning an error, which is not something to
        // let unwind through a held mutex.
        let engine = AVAudioEngine()
        // A cushion of a quarter of the ring, floored so a tiny buffer still
        // gets a couple of Core Audio pulls of slack. Enough to ride normal
        // Wi-Fi jitter, small enough that the added latency stays well inside
        // lip-sync tolerance. A fresh state per start re-primes on every
        // (re)connection.
        // Three quarters of the ring is the deepest the cushion may grow, so a
        // link bad enough to keep raising it still leaves the producer a
        // quarter of the buffer to write into.
        let state = RenderState(targetFrames: max(ring.capacityFrames / 4, 512),
                                ceilingFrames: ring.capacityFrames * 3 / 4)
        let source = AVAudioSourceNode(format: format,
                                       renderBlock: Self.renderBlock(ring: ring,
                                                                     channelCount: ring.channelCount,
                                                                     state: state))
        engine.attach(source)
        // The connection format has to be deinterleaved; engine nodes reject an
        // interleaved one. The source node keeps its own interleaved format and
        // deinterleaves on the way out, so the ring stays as the decoder wrote it.
        do {
            try engine.connectNode(source, to: engine.outputNode, format: format.deinterleaved)
        } catch {
            ServalLog.failure(.audioEngineFailed, """
                The audio engine would not connect its output node, so this stream has no sound: \
                \(error.localizedDescription)
                """)
            return nil
        }
        engine.prepare()

        // Bound to this engine rather than to every engine in the process. The
        // microphone owns a second AVAudioEngine and posts its own changes;
        // `object: nil` would have each one restarting the other. `queue: nil`
        // runs the block wherever the notification was posted, so it does the
        // one safe thing there and hands the work to the rebuild queue.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            rebuilds.async { self.rebuild() }
        }

        // Retire the old graph before publishing the new one. Taking the old
        // engine out and putting the new one in inside one `withLock` does not
        // compile: the new engine was built in this isolation context, so
        // merging it into the mutex's region while handing the old one back out
        // means the compiler can no longer prove the protected state is
        // disconnected. Two acquisitions say the same thing and read as what
        // actually happens.
        let previousEngine = control.withLock { control -> AVAudioEngine? in
            let previous = control.engine
            control.engine = nil
            control.source = nil
            control.renderState = nil
            return previous
        }
        // Observer first, so an engine that posts one more change on its way
        // down cannot queue a rebuild of the graph that is replacing it.
        if let previous = swapObserver(observer) { NotificationCenter.default.removeObserver(previous) }
        previousEngine?.stop()

        let published = control.withLock { control -> Bool in
            // stop() or cleanup() ran while this graph was being built. Their
            // `running = false` stands, and the engine built here is dropped
            // unstarted.
            if rebuilding && !control.running { return false }
            control.engine = engine
            control.source = source
            control.renderState = state
            control.running = true
            return true
        }
        guard published else {
            if let observer = swapObserver(nil) { NotificationCenter.default.removeObserver(observer) }
            return nil
        }

        do {
            try engine.start()
        } catch {
            // There is nothing to fail the connection with: the core's start
            // callback returns void. A stream that runs without sound beats a
            // stream that drops because a speaker went missing. A failed
            // rebuild keeps `running` so `rebuild(attempt:)` can try again; a
            // failed first start has nothing to retry against.
            if !rebuilding { control.withLock { $0.running = false } }
            ServalLog.failure(.audioEngineFailed, """
                The audio engine would not start, so this stream has no sound: \
                \(error.localizedDescription)
                """)
            return nil
        }

        // stop() or cleanup() can also land between the publish above and the
        // start. They find an engine that is not running yet and have nothing to
        // stop, so a rebuild that started it afterwards would leave playback
        // running with no stream behind it.
        if rebuilding, !control.withLock({ $0.running }) {
            engine.stop()
            return nil
        }

        let deviceRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        control.withLock { $0.deviceRate = deviceRate }
        return deviceRate
    }

    /// Rebuilds playback after the output hardware changed under it.
    ///
    /// `AVAudioEngine` stops itself and drops its connections when the device
    /// it is running on reconfigures, then posts
    /// `AVAudioEngineConfigurationChange` to say so. Nothing else restarts it.
    /// Opening a Bluetooth headset's microphone switches the headset to its
    /// voice profile, which reconfigures the output half too, and without this
    /// the stream stays silent for the rest of the session with no error
    /// logged, because `AUD-005` has already been written. Unplugging a USB
    /// interface or changing the default output mid-stream does the same.
    ///
    /// Runs on ``rebuilds``. It touches no play-path field, so the decode thread
    /// the C core owns sees nothing change underneath it.
    ///
    /// A device that is still switching often refuses the first start (a
    /// Bluetooth headset changing profile takes a second or two) and accepts one
    /// a moment later, but a failed engine posts no configuration change, so
    /// nothing else would ever look again and the stream stayed silent. A failed
    /// rebuild retries after each delay in ``rebuildRetryDelays``, then gives up.
    /// A retry carries the ring of the stream that scheduled it: `setup()` makes
    /// a new ring per stream, so a different ring means that stream ended and
    /// the next one is starting, and rebuilding now would race its `start()`.
    private func rebuild(attempt: Int = 0, expecting scheduledRing: AudioRingBuffer? = nil) {
        let (running, format, ring, previousRate) = control.withLock {
            ($0.running, $0.format, $0.ring, $0.deviceRate)
        }
        guard running, let format, let ring else { return }
        if let scheduledRing, scheduledRing !== ring { return }
        // A retry that finds a working engine has nothing left to do: another
        // rebuild got there first. `isRunning` is asked outside the mutex so no
        // AVAudioEngine call runs under it.
        if attempt > 0, let current = control.withLock({ $0.engine }), current.isRunning { return }
        guard let deviceRate = buildGraph(format: format, ring: ring, rebuilding: true) else {
            guard attempt < Self.rebuildRetryDelays.count,
                  control.withLock({ $0.running }) else { return }
            rebuilds.asyncAfter(deadline: .now() + Self.rebuildRetryDelays[attempt]) { [weak self] in
                self?.rebuild(attempt: attempt + 1, expecting: ring)
            }
            return
        }

        ServalLog.event(.audioOutputRebuilt, """
            Playback restarted because the output hardware changed: \
            \(previousRate.map { "\(Int($0)) Hz" } ?? "an unknown rate") became \
            \(Int(deviceRate)) Hz. A Bluetooth headset whose microphone is open \
            reports its voice-profile rate here and cannot do better until the \
            microphone stops.
            """)
    }

    public func stop() {
        // `running` goes first: a configuration change that lands between here
        // and `cleanup` must not build a graph for a stream that is ending.
        let engine = control.withLock { control -> AVAudioEngine? in
            control.running = false
            return control.engine
        }
        engine?.stop()
    }

    public func cleanup() {
        // The core joins its audio thread before calling this, so the play-path
        // fields have no reader left.
        let engine = control.withLock { control -> AVAudioEngine? in
            let engine = control.engine
            control.engine = nil
            control.source = nil
            control.running = false
            control.deviceRate = nil
            return engine
        }
        // Outside the mutex on purpose: dropping an observer can wait on the
        // thread its block was going to run on, and that block reaches for this
        // same mutex.
        if let observer = swapObserver(nil) { NotificationCenter.default.removeObserver(observer) }
        engine?.stop()
        decoder = nil
        workgroup = nil
        // The ring outlives the connection so the counters can still be read
        // after the stream ends. Its storage goes when this object does.
    }

    // MARK: - The hot path

    /// Decodes one packet and hands it to the render thread.
    ///
    /// Called on the C core's audio thread, roughly every 5 ms. It does not
    /// block, does not `await`, does not hop actors, does not allocate, and
    /// takes no lock. `sample` is the core's memory and is read only during
    /// this call.
    ///
    /// A packet that arrives before ``setup(configuration:opus:)`` does nothing.
    /// So does a packet that arrives when the ring is full: it is counted in
    /// ``droppedPackets`` and thrown away, because keeping it would only push
    /// the whole stream further behind the game.
    /// Fills the gap a lost packet left with one packet of silence.
    ///
    /// True concealment is libopus interpolating from what it decoded last,
    /// which an `AudioConverterRef` cannot be asked to do. Silence of the right
    /// length is the honest approximation: it keeps the ring buffer's depth
    /// tracking real time, so a burst of loss does not quietly pull playback
    /// ahead of the host. The count is what says loss happened.
    public func concealLostPacket() {
        guard let ring, let scratch, channelCount > 0 else { return }
        ring.recordLostPacket()
        // scratch is already the size of one decoded packet.
        scratch.update(repeating: 0)
        _ = ring.write(UnsafeBufferPointer(scratch))
    }

    public func play(sample: UnsafeRawBufferPointer) {
        guard let decoder, let ring, let scratch, channelCount > 0 else { return }

        var token = __os_workgroup_join_token_s()
        var joined = false
        if let workgroup {
            joined = __os_workgroup_join(workgroup, &token) == 0
        }
        defer {
            if joined, let workgroup {
                __os_workgroup_leave(workgroup, &token)
            }
        }

        let frames: Int
        do {
            frames = try decoder.decode(sample, into: scratch)
        } catch {
            // One bad packet is a gap, not a broken stream. Logging it here
            // would allocate on a real-time thread, so it does not.
            return
        }
        guard frames > 0 else { return }

        ring.write(UnsafeBufferPointer(start: scratch.baseAddress,
                                       count: min(frames * channelCount, scratch.count)))
    }

    /// The render thread's rebuffering state.
    ///
    /// The ring reads one pull's worth per callback, so once it drains to empty
    /// it stays there: the producer's samples are consumed the moment they
    /// arrive and the depth never climbs back off the floor. Every pull then
    /// comes up a little short and fills the rest with silence, which is what a
    /// starved ring sounds like, a continuous crackle that does not clear on its
    /// own. Pausing the source at the host and resuming it was the only way to
    /// get sound back, because that drained and re-primed the pipeline by hand.
    ///
    /// So after a full underrun the block stops draining and waits for the
    /// producer to rebuild a cushion before it reads again. That is one
    /// mechanism doing two jobs: it primes cleanly at the start of a stream, and
    /// it recovers by itself from a network stall, the AWDL burst that empties
    /// the ring mid-stream being the one that prompted it.
    ///
    /// `@unchecked Sendable` and a plain `Bool`: this is touched only on the
    /// render thread, so it needs no atomic. The ring's own indices are the
    /// cross-thread part. Not `private`, so the state machine can be tested
    /// directly; nothing outside this file constructs one.
    final class RenderState: @unchecked Sendable {
        private(set) var primed = false

        /// The cushion the stream started with, and the shallowest it will go
        /// back to.
        let floorFrames: Int
        /// The deepest the cushion may grow. Room is left below the ring's own
        /// capacity so the producer still has somewhere to write.
        let ceilingFrames: Int
        /// The cushion in force now. It grows on a starvation and decays back
        /// toward the floor while the stream behaves.
        ///
        /// Not a constant, because the 21.3 ms floor is too thin for some
        /// links. Pinned there, a stream over Wi-Fi starved 23 times in 134
        /// seconds, once every six seconds, which is audible as intermittent
        /// static.
        ///
        /// An atomic because the render thread writes it and the once-a-second
        /// sampler reads it. Still one writer; the atomic is only so the read
        /// is defined.
        private let target = Atomic<Int>(0)
        var targetFrames: Int { target.load(ordering: .relaxed) }

        /// Two Opus packets at 48 kHz. Growth is deliberately twice the decay
        /// step: a starvation is hard evidence about this link, and a quiet
        /// stretch is only the absence of evidence, so the cushion believes the
        /// bad news faster than the good.
        private static let growthFrames = 480
        /// One packet given back at a time.
        private static let decayFrames = 240
        /// Roughly a minute of clean pulls before giving any of it back.
        ///
        /// Not ten seconds: at ten the cushion decayed as fast as the link
        /// starved, oscillating between 21 and 36 ms and never reaching a depth
        /// that held: 14 starvations in 156 seconds, still audible. A cushion
        /// is only worth what it holds across the gaps between dropouts, so the
        /// decay window has to be longer than those gaps are.
        private static let decayPulls = 5580
        private var cleanPulls = 0

        /// Above this, playback gives a frame back per pull until the depth is
        /// in range again. Twice the cushion, so ordinary jitter around it
        /// never triggers and only a buffer that has genuinely ratcheted does.
        var highWatermarkFrames: Int { targetFrames * 2 }

        init(targetFrames: Int, ceilingFrames: Int) {
            self.floorFrames = targetFrames
            self.ceilingFrames = max(targetFrames, ceilingFrames)
            target.store(targetFrames, ordering: .relaxed)
        }

        /// What this pull should do, given the ring's current depth.
        enum Decision: Equatable {
            /// Rebuffering. Emit silence and do not read, so the cushion can
            /// rebuild instead of being eaten packet by packet as it arrives.
            case hold
            /// The cushion just refilled. Trim to the target, fade in, then read.
            case resume
            /// Ordinary playback.
            case play
        }

        /// Primes once the depth reaches the target and stays primed until
        /// ``drained``. The pull that primes is reported separately because it
        /// is the one that has to trim, and it is the only moment in the stream
        /// where discarding audio costs nothing: the output is already silent.
        func decide(depthFrames: Int) -> Decision {
            if primed { return .play }
            guard depthFrames >= targetFrames else { return .hold }
            primed = true
            return .resume
        }

        /// The ring came up completely empty; go back to rebuffering, and take
        /// the hint that the cushion in force was not enough for this link.
        func drained() {
            primed = false
            cleanPulls = 0
            target.store(min(ceilingFrames, targetFrames + Self.growthFrames), ordering: .relaxed)
        }

        /// A pull that came back full. Enough of them in a row and the cushion
        /// gives a step back, so a link that misbehaved once during a bad
        /// minute does not keep paying for it all session.
        func noteCleanPull() {
            guard targetFrames > floorFrames else { return }
            cleanPulls += 1
            guard cleanPulls >= Self.decayPulls else { return }
            cleanPulls = 0
            target.store(max(floorFrames, targetFrames - Self.decayFrames), ordering: .relaxed)
        }
    }

    /// Pulls from the ring on Core Audio's render thread. Lock-free, allocation
    /// free, silent rather than stale when the ring runs dry, and rebuffering
    /// rather than crackling once it has run dry completely.
    private static func renderBlock(ring: AudioRingBuffer,
                                    channelCount: Int,
                                    state: RenderState) -> AVAudioSourceNodeRenderBlock {
        { isSilence, _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            // The node's format is interleaved, so Core Audio hands over one
            // buffer holding every channel.
            guard buffers.count > 0, let base = buffers[0].mData else {
                isSilence.pointee = true
                return noErr
            }
            let wanted = min(Int(frameCount) * channelCount,
                             Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            guard wanted > 0 else {
                isSilence.pointee = true
                return noErr
            }
            let destination = UnsafeMutableBufferPointer<Float>(
                start: base.assumingMemoryBound(to: Float.self), count: wanted)

            // While rebuffering, do not drain the ring. Hold silence until the
            // producer has put back a cushion, then play. This is the whole
            // self-recovery: without it a drained ring never refills, because
            // the consumer keeps eating each packet as it lands.
            let decision = state.decide(depthFrames: ring.depthFrames)
            guard decision != .hold else {
                destination.update(repeating: 0)
                isSilence.pointee = true
                return noErr
            }
            if decision == .resume {
                // Come back at the target depth, not at whatever the host's
                // catch-up burst left behind. Without this the ring keeps every
                // frame that piled up during the silence and plays all of it
                // late for the rest of the session, which is how three dropouts
                // walked one measured stream from 20 ms to 56 ms of standing
                // audio latency.
                ring.trim(toDepthFrames: state.targetFrames)
            }

            let filled = ring.read(into: destination)
            if filled == wanted { state.noteCleanPull() }
            if filled < wanted {
                // An underrun. Silence is the only honest answer; repeating the
                // last block would sound worse than the gap it hides.
                destination.baseAddress!.advanced(by: filled)
                    .update(repeating: 0, count: wanted - filled)
                // Ramp the samples we do have down to zero rather than stopping
                // mid-waveform. The gap is unavoidable; the click at its edge is
                // not, and a step from full amplitude to silence is the loudest
                // part of a dropout.
                Self.fade(destination, from: max(0, filled - Self.fadeSamples), to: filled,
                          startingAt: 1, endingAt: 0)
                if filled == 0 {
                    // The ring emptied. Stop draining and rebuild a cushion
                    // rather than crackle along the floor until something else
                    // re-primes the pipeline.
                    state.drained()
                    isSilence.pointee = true
                }
            } else if decision == .resume {
                // The other edge of the same gap.
                Self.fade(destination, from: 0, to: min(Self.fadeSamples, filled),
                          startingAt: 0, endingAt: 1)
            } else if filled == wanted, ring.depthFrames > state.highWatermarkFrames {
                // The slow half of the ratchet, and the half the recovery trim
                // above cannot reach. `drained()` only fires on a pull that
                // came back completely empty, so a short pull that still
                // returned something never re-primes and never trims, while the
                // frames it did not read stay in the ring. Measured: eleven of
                // those in one session walked the depth from 24 ms to 46 ms
                // with no single dramatic jump, so trimming only the full-drain
                // case leaves the buffer climbing.
                //
                // So above the watermark, give one frame back per pull. At this
                // callback rate that is a couple of milliseconds a second, one
                // sample in five hundred, and it stops the moment the depth is
                // back in range rather than running as a steady state. If the
                // tape ever shows it running continuously it wants a real
                // interpolating resampler instead, which is a bigger change
                // than the ratchet justified on its own.
                ring.trim(toDepthFrames: ring.depthFrames - 1)
            }
            return noErr
        }
    }

    /// Roughly 2 ms at 48 kHz stereo, in interleaved samples. Long enough that
    /// the step is inaudible, short enough that it costs no perceptible attack.
    private static let fadeSamples = 192

    /// Linear gain ramp across `from..<to`, in place. Allocation free and
    /// branch light, because this runs on Core Audio's render thread.
    private static func fade(_ buffer: UnsafeMutableBufferPointer<Float>,
                             from: Int, to: Int,
                             startingAt start: Float, endingAt end: Float) {
        let count = to - from
        guard count > 0 else { return }
        let step = (end - start) / Float(count)
        var gain = start
        for i in from..<to {
            buffer[i] *= gain
            gain += step
        }
    }

    // MARK: - Counters

    /// Frames handed to the output device since setup, a frame being one sample
    /// per channel. Silence inserted during an underrun is not counted, because
    /// nobody sent it.
    public var playedFrames: Int {
        counters?.playedFrameCount ?? 0
    }

    /// Packets the decoder produced that the ring had no room for.
    public var droppedPackets: Int {
        counters?.droppedPackets ?? 0
    }

    /// How much audio is buffered, in milliseconds. This is the latency the
    /// renderer itself adds on top of the network and the output device, and
    /// it is the audio half of the question "why does this feel behind".
    public var bufferMilliseconds: Double {
        guard let counters, counters.capacityFrames > 0 else { return 0 }
        let rate = Double(sampleRate)
        guard rate > 0 else { return 0 }
        return Double(counters.depthFrames) / rate * 1000
    }

    /// Packets the network lost, which the renderer filled with silence.
    public var lostPackets: Int {
        counters?.lostPackets ?? 0
    }

    /// Render pulls the ring could not fill, meaning playback starved. Read for
    /// the overlay. A count that climbs steadily through a session while
    /// ``droppedPackets`` stays flat is the clock-drift signature: the consumer
    /// clock is faster than the producer clock, so the ring walks empty.
    public var bufferUnderruns: Int {
        counters?.underrunCount ?? 0
    }

    /// Frames the producer wrote since setup. Compared against ``playedFrames``
    /// over a whole session, `played / written - 1` is the difference between
    /// the host's audio clock and this Mac's output clock, in parts per
    /// million. That number is what separates a ring emptied by clock drift
    /// from one emptied by a network burst, and the two want opposite fixes.
    public var writtenFrames: Int {
        counters?.writtenFrameCount ?? 0
    }

    /// Times playback went from filled pulls to short ones. ``bufferUnderruns``
    /// counts every short pull; this counts the episodes they belong to.
    public var bufferStarvations: Int {
        counters?.starvationCount ?? 0
    }

    /// The cushion playback is currently holding, in milliseconds. Starts at
    /// the floor, grows a packet per starvation, decays back while clean.
    public var bufferTargetMilliseconds: Double {
        guard sampleRate > 0, let state = control.withLock({ $0.renderState }) else { return 0 }
        return Double(state.targetFrames) / Double(sampleRate) * 1000
    }

    /// Frames discarded on recovery to stop the buffer ratcheting deeper with
    /// every dropout. Expect this to move only alongside ``bufferStarvations``;
    /// a count climbing while starvations stay flat would mean something is
    /// trimming outside a recovery, which nothing should be.
    public var trimmedFrames: Int {
        counters?.trimmedFrameCount ?? 0
    }

    /// The shallowest and deepest the ring was seen at a render pull since the
    /// last call, in milliseconds, then the window restarts. Call from the 1 Hz
    /// sampler only. ``bufferMilliseconds`` is one instant a second and cannot
    /// see a ring that drains and refills inside that second; this can.
    public func takeBufferRangeMilliseconds() -> (minimum: Double, maximum: Double) {
        guard let counters, sampleRate > 0 else { return (0, 0) }
        let range = counters.takeDepthRange()
        let rate = Double(sampleRate)
        return (Double(range.minimum) / rate * 1000, Double(range.maximum) / rate * 1000)
    }

    /// Frames buffered right now, which is the latency this renderer is adding
    /// on top of the network and the output device.
    public var bufferDepth: Int {
        counters?.depthFrames ?? 0
    }

    /// Frames the ring could hold. Constant after setup, zero before it.
    public var bufferCapacity: Int {
        counters?.capacityFrames ?? 0
    }

    /// The ring the render thread drains. Internal so a test can read what
    /// ``play(sample:)`` produced without an output device in the machine.
    var outputBuffer: AudioRingBuffer? {
        control.withLock { $0.ring }
    }

    private var counters: AudioRingBuffer? { outputBuffer }

    // MARK: - Output format

    /// The interleaved float format for the decoded stream.
    ///
    /// Stereo and mono go through the exact `channels:` initializer the stereo
    /// path always used, so that path is byte-for-byte unchanged. Core Audio
    /// refuses to build a format for more than two channels without a channel
    /// layout, so surround carries an explicit one whose channel order matches
    /// the order libopus decodes into.
    static func outputFormat(channelCount: Int, sampleRate: Double) -> AVAudioFormat? {
        if channelCount <= 2 {
            return AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                 sampleRate: sampleRate,
                                 channels: AVAudioChannelCount(channelCount),
                                 interleaved: true)
        }
        guard let layout = surroundLayout(channelCount: channelCount) else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32,
                             sampleRate: sampleRate,
                             interleaved: true,
                             channelLayout: layout)
    }

    /// A channel layout for a surround stream, labelled in the moonlight decode
    /// order the ``OpusStreamConfiguration`` mapping produces: front L, front R,
    /// centre, LFE, then back L/R and side L/R. Building it from explicit channel
    /// labels rather than a preset tag is what keeps 7.1's back and side pairs in
    /// the order the decoder wrote them; the nearest preset tag
    /// (`MPEG_7_1_C`) lists side before back and would swap them.
    static func surroundLayout(channelCount: Int) -> AVAudioChannelLayout? {
        let labels: [AudioChannelLabel]
        switch channelCount {
        case 6:
            labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right,
                      kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
                      kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        case 8:
            labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right,
                      kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
                      // Moonlight's "back" pair is Core Audio's rear surround, its
                      // "side" pair is Core Audio's plain surround.
                      kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
                      kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        default:
            return nil
        }

        // AudioChannelLayout ends in a variable-length array of descriptions, so
        // it is allocated by hand at the size the channel count needs rather than
        // as a fixed-size value.
        let count = labels.count
        let size = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
            + count * MemoryLayout<AudioChannelDescription>.stride
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: size, alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { raw.deallocate() }
        let layout = raw.bindMemory(to: AudioChannelLayout.self, capacity: 1)
        layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.pointee.mChannelBitmap = AudioChannelBitmap(rawValue: 0)
        layout.pointee.mNumberChannelDescriptions = UInt32(count)
        let descriptions = UnsafeMutableRawPointer(mutating: raw)
            .advanced(by: MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!)
            .bindMemory(to: AudioChannelDescription.self, capacity: count)
        for index in 0..<count {
            descriptions[index].mChannelLabel = labels[index]
            descriptions[index].mChannelFlags = AudioChannelFlags(rawValue: 0)
            descriptions[index].mCoordinates = (0, 0, 0)
        }
        return AVAudioChannelLayout(layout: layout)
    }
}

private extension AVAudioFormat {
    /// The same format with the channels pulled apart, which is the only shape
    /// an `AVAudioEngine` connection accepts. Multichannel carries its channel
    /// layout across; stereo and mono keep the unchanged `channels:` path.
    var deinterleaved: AVAudioFormat {
        if channelCount > 2, let layout = channelLayout {
            return AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                 sampleRate: sampleRate,
                                 interleaved: false,
                                 channelLayout: layout)
        }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32,
                             sampleRate: sampleRate,
                             channels: channelCount,
                             interleaved: false) ?? self
    }
}

import Synchronization

/// The fixed-size handoff between the C core's audio thread and Core Audio's
/// render thread.
///
/// One producer, one consumer, no lock. The producer is whichever thread the
/// core calls ``AudioRenderer/play(sample:)`` on; the consumer is the render
/// thread inside `AVAudioEngine`. Neither ever waits for the other, and neither
/// allocates: the storage is one allocation made in ``init(capacity:channelCount:)``
/// and freed in `deinit`.
///
/// ### Why a ring and not a queue
///
/// A queue that grows absorbs a slow consumer by adding latency without bound,
/// which for audio means the stream drifts further behind the game with every
/// hiccup and never recovers. A fixed ring cannot drift: when it is full the
/// producer drops the packet it was holding and ``droppedPackets`` moves. The
/// depth self-regulates, because the consumer drains at the output device's
/// rate and the producer fills at the host's, and those are the same rate.
///
/// ### Indices
///
/// ``writeIndex`` and ``readIndex`` count samples written and read since the
/// start of the stream and never wrap; the position in storage is the index
/// modulo ``capacity``. Monotonic counters make full and empty distinguishable
/// without spending a slot on the distinction, and the difference between them
/// is the depth directly. At 48 kHz stereo an `Int` takes about three million
/// years to overflow.
///
/// The producer publishes its samples with a releasing store to ``writeIndex``
/// after the copy, and the consumer reads it with an acquiring load before
/// touching storage; the reverse pair covers space being freed. That is the
/// whole synchronisation.
///
/// Everything here counts *samples*, meaning individual `Float` values in an
/// interleaved buffer. Frames, meaning one sample per channel, are what the
/// counters report, because that is what a listener would call a sample.
final class AudioRingBuffer: @unchecked Sendable {
    // @unchecked because the storage is an UnsafeMutableBufferPointer, which is
    // not Sendable, and because the two index atomics are what make concurrent
    // access safe rather than any property the compiler can see. The rules the
    // conformance stands on: exactly one thread calls write, exactly one calls
    // read, and every other member is either immutable or an atomic counter.

    /// Interleaved sample slots, allocated once.
    let capacity: Int
    let channelCount: Int

    private let storage: UnsafeMutableBufferPointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    private let playedFrames = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)
    private let lost = Atomic<Int>(0)
    private let underruns = Atomic<Int>(0)
    /// Frames the producer put in, cumulative. Against ``playedFrameCount``
    /// this is the whole clock-drift question: two clocks nominally at the same
    /// rate, and the ratio of what one wrote to what the other read says
    /// whether they actually are.
    private let written = Atomic<Int>(0)
    /// Starvation *episodes*, meaning transitions into short pulls rather than
    /// short pulls. ``underrunCount`` counts every short pull, so one bad
    /// moment that spans five render callbacks reads as five, and a session
    /// summary of "10 underruns" cannot be told from two.
    private let starvations = Atomic<Int>(0)
    private let wasShort = Atomic<Bool>(false)
    /// Frames thrown away on recovery, cumulative. See ``trim(toDepthFrames:)``.
    private let trimmed = Atomic<Int>(0)
    /// The depth range seen at the render pulls since the last drain. Sampled
    /// where starvation actually happens rather than once a second from
    /// elsewhere: a ring that empties and refills between two 1 Hz samples is
    /// invisible to them and audible to the listener.
    private let depthMinFrames = Atomic<Int>(Int.max)
    private let depthMaxFrames = Atomic<Int>(0)

    /// `capacity` is in samples and is rounded up to a whole number of frames,
    /// so a partial frame can never sit at the boundary.
    init(capacity: Int, channelCount: Int) {
        precondition(channelCount > 0, "an audio ring needs at least one channel")
        precondition(capacity >= channelCount, "an audio ring needs room for at least one frame")
        let rounded = (capacity / channelCount) * channelCount
        self.capacity = rounded
        self.channelCount = channelCount
        self.storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: rounded)
        self.storage.initialize(repeating: 0)
    }

    deinit {
        storage.deallocate()
    }

    // MARK: - Producer

    /// Copies one decoded packet in, or drops it whole.
    ///
    /// A partial write would tear a frame across the channel interleave and put
    /// every later frame out of phase, so the choice is all or nothing. Returns
    /// false when the packet did not fit, having already counted it in
    /// ``droppedPackets``.
    ///
    /// Called on the producer thread only. Takes no lock and allocates nothing.
    @discardableResult
    func write(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        guard let source = samples.baseAddress, !samples.isEmpty else { return true }
        let count = samples.count

        // writeIndex is ours; only readIndex can move underneath us, and it only
        // ever frees space, so a stale read is conservative rather than wrong.
        let write = writeIndex.load(ordering: .relaxed)
        let read = readIndex.load(ordering: .acquiring)
        guard count <= capacity - (write - read) else {
            dropped.wrappingAdd(1, ordering: .relaxed)
            return false
        }

        let start = write % capacity
        let firstRun = min(count, capacity - start)
        storage.baseAddress!.advanced(by: start).update(from: source, count: firstRun)
        if firstRun < count {
            storage.baseAddress!.update(from: source.advanced(by: firstRun), count: count - firstRun)
        }

        // Publishes the copy above. Nothing before this store may be reordered
        // past it, which is what lets the consumer trust the samples it finds.
        writeIndex.store(write + count, ordering: .releasing)
        written.wrappingAdd(count / channelCount, ordering: .relaxed)
        return true
    }

    // MARK: - Consumer

    /// Fills as much of `destination` as there is audio for and returns how many
    /// samples that was. A short return is an underrun; the caller decides what
    /// silence to put in the rest.
    ///
    /// Called on the consumer thread only. Takes no lock and allocates nothing.
    func read(into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        guard let target = destination.baseAddress, !destination.isEmpty else { return 0 }

        let read = readIndex.load(ordering: .relaxed)
        let write = writeIndex.load(ordering: .acquiring)
        let available = min(write - read, destination.count)
        // The depth this pull found, recorded before any of it is consumed.
        // This is the instant a shallow ring becomes silence, so it is the
        // instant worth sampling.
        observeDepth((write - read) / channelCount)
        // A pull the ring cannot fill completely is an underrun: the consumer
        // asked for `destination.count` samples and the producer had not put
        // that many there yet. Counting it here, once per short pull, is what
        // makes a starving ring visible; the caller still fills the gap with
        // silence. A clean stream underruns only during the first pulls before
        // the producer gets ahead.
        if available < destination.count {
            underruns.wrappingAdd(1, ordering: .relaxed)
            // The episode is the edge, not the level. Without this a single
            // stall spanning five callbacks is indistinguishable from five
            // separate ones, which is exactly the ambiguity the session
            // summaries could not resolve.
            if !wasShort.exchange(true, ordering: .relaxed) {
                starvations.wrappingAdd(1, ordering: .relaxed)
            }
        } else {
            wasShort.store(false, ordering: .relaxed)
        }
        guard available > 0 else { return 0 }

        let start = read % capacity
        let firstRun = min(available, capacity - start)
        target.update(from: storage.baseAddress!.advanced(by: start), count: firstRun)
        if firstRun < available {
            target.advanced(by: firstRun).update(from: storage.baseAddress!, count: available - firstRun)
        }

        // Frees the space above for the producer, and only after the copy out.
        readIndex.store(read + available, ordering: .releasing)
        playedFrames.wrappingAdd(available / channelCount, ordering: .relaxed)
        return available
    }

    // MARK: - Counters

    /// Frames handed to the output device since setup. Silence inserted during
    /// an underrun is not counted, because nobody sent it.
    var playedFrameCount: Int {
        playedFrames.load(ordering: .relaxed)
    }

    /// Packets the producer had nowhere to put.
    var droppedPackets: Int {
        dropped.load(ordering: .relaxed)
    }

    /// Packets the host sent that never arrived, which the core reports and
    /// the renderer fills with silence. Distinct from ``droppedPackets``:
    /// those arrived and had nowhere to go, these never arrived at all.
    var lostPackets: Int {
        lost.load(ordering: .relaxed)
    }

    /// Counts one packet the network lost.
    func recordLostPacket() {
        lost.wrappingAdd(1, ordering: .relaxed)
    }

    /// Render pulls the ring could not fill completely, meaning the consumer
    /// drained faster than the producer supplied. Distinct from
    /// ``droppedPackets``, which is the opposite end: the producer supplied
    /// faster than the consumer drained and the ring was full. A steady walk of
    /// one of these two while the other stays flat is the clock-drift signature,
    /// because a producer and consumer running at slightly different rates fill
    /// the ring toward whichever end their rate difference points.
    var underrunCount: Int {
        underruns.load(ordering: .relaxed)
    }

    /// Frames sitting in the buffer right now, which is the latency the ring
    /// itself is adding. Read from any thread; it is a sample of a moving
    /// value, not a promise.
    var depthFrames: Int {
        let write = writeIndex.load(ordering: .relaxed)
        let read = readIndex.load(ordering: .relaxed)
        return max(0, write - read) / channelCount
    }

    /// Frames the buffer could hold if it were empty.
    var capacityFrames: Int {
        capacity / channelCount
    }

    /// Discards everything above `frames`, returning how many frames went.
    ///
    /// Without this the buffer ratchets deeper on every dropout and never comes
    /// back. A network gap drains the ring, the consumer stops reading to
    /// rebuild its cushion, and the host then catches up with a burst. That
    /// burst lands in a ring nobody is draining, so by the time the depth is
    /// checked again it is far past the target and playback resumes there. One
    /// measured session walked from 20 ms to 56 ms in three minutes across
    /// three dropouts, while the clocks themselves were within 11 ppm over two
    /// uninterrupted minutes. Nothing was drifting. The buffer was ratcheting.
    ///
    /// Called from the consumer thread only, at the one instant discarding
    /// audio is free: the output is already silent because the ring just ran
    /// dry, so the samples being dropped were never going to be heard on time
    /// anyway. Dropping them here is the difference between a gap and a gap
    /// followed by permanent latency.
    @discardableResult
    func trim(toDepthFrames frames: Int) -> Int {
        let read = readIndex.load(ordering: .relaxed)
        let write = writeIndex.load(ordering: .acquiring)
        let keep = max(0, frames) * channelCount
        let excess = (write - read) - keep
        guard excess > 0 else { return 0 }
        // Only the read index moves. The producer is writing ahead of it and
        // never looks at where it has been, so advancing it frees space rather
        // than racing anything.
        readIndex.store(read + excess, ordering: .releasing)
        trimmed.wrappingAdd(excess / channelCount, ordering: .relaxed)
        return excess / channelCount
    }

    /// Frames the producer wrote, cumulative. The denominator of the drift
    /// ratio whose numerator is ``playedFrameCount``.
    var writtenFrameCount: Int {
        written.load(ordering: .relaxed)
    }

    /// Frames discarded by ``trim(toDepthFrames:)``, cumulative. A count that
    /// climbs while ``starvationCount`` stays flat would mean something is
    /// trimming outside a recovery, which nothing should be.
    var trimmedFrameCount: Int {
        trimmed.load(ordering: .relaxed)
    }

    /// Times the ring went from filling pulls to short ones. See
    /// ``starvations``.
    var starvationCount: Int {
        starvations.load(ordering: .relaxed)
    }

    /// The depth range the render pulls saw since the last call, in frames,
    /// then the window starts over. Drained by the 1 Hz sampler and nobody
    /// else; a second reader would take half of each other's window. Returns
    /// zeroes when no pull happened, which is what a stopped engine looks like.
    func takeDepthRange() -> (minimum: Int, maximum: Int) {
        let low = depthMinFrames.exchange(Int.max, ordering: .relaxed)
        let high = depthMaxFrames.exchange(0, ordering: .relaxed)
        return (low == Int.max ? 0 : low, high)
    }

    /// Folds one pull's depth into the open window. Two lock-free maxima, the
    /// same compare-exchange shape the video counters use, because this runs on
    /// Core Audio's render thread and may not wait for anything.
    private func observeDepth(_ frames: Int) {
        var high = depthMaxFrames.load(ordering: .relaxed)
        while frames > high {
            let (exchanged, current) = depthMaxFrames.compareExchange(
                expected: high, desired: frames, ordering: .relaxed)
            if exchanged { break }
            high = current
        }
        var low = depthMinFrames.load(ordering: .relaxed)
        while frames < low {
            let (exchanged, current) = depthMinFrames.compareExchange(
                expected: low, desired: frames, ordering: .relaxed)
            if exchanged { break }
            low = current
        }
    }
}

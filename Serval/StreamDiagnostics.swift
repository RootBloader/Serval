import Foundation
import MoonlightCore

/// Measures how far behind the main thread runs, with a strict 25 ms heartbeat
/// on the main queue that notes how late each fire arrives.
///
/// A late heartbeat is the same stall a late input event sat in: if the worst
/// stall climbs in the same seconds as the input waiting worsts, the main thread
/// is the bottleneck. Forty trivial fires a second, so it only runs under
/// Advanced Profiling, where a measurable cost is the point.
@MainActor
final class MainThreadStallProbe {
    private static let intervalMilliseconds = 25
    private var timer: DispatchSourceTimer?
    private var lastFire: UInt64 = 0
    private var worstStallMilliseconds = 0.0

    func start() {
        stop()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(Self.intervalMilliseconds),
                       repeating: .milliseconds(Self.intervalMilliseconds),
                       leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if lastFire != 0 {
                let stall = Double(now - lastFire) / 1_000_000 - Double(Self.intervalMilliseconds)
                if stall > worstStallMilliseconds { worstStallMilliseconds = stall }
            }
            lastFire = now
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        lastFire = 0
        worstStallMilliseconds = 0
    }

    /// The worst stall since last asked, then the window starts over.
    func take() -> Double {
        defer { worstStallMilliseconds = 0 }
        return (worstStallMilliseconds * 10).rounded() / 10
    }
}

/// Watches the display's extended-range state far faster than the 1 Hz tape
/// can, because "the picture flashes several times a second" is invisible to a
/// once-a-second sample: a signal that alternates between samples reads as a
/// constant, which is how four HDR fixes got argued from tapes that could not
/// see the thing being argued about.
///
/// Two questions, neither answerable from the existing statistics. Is the
/// display's EDR headroom moving inside a second? And does the layer's dynamic
/// range ever differ from what the negotiated format says it should be. Sixty
/// reads a second of two properties, so it runs only under Advanced Profiling,
/// the same bar the main-thread stall probe sits behind.
@MainActor
final class DisplayColorProbe {
    private static let intervalMilliseconds = 16
    private var timer: DispatchSourceTimer?

    private var minHeadroom = Double.infinity
    private var maxHeadroom = 0.0
    private var headroomChanges = 0
    private var lastHeadroom = Double.nan
    /// Times the layer's own dynamic range was seen to change.
    private var layerChanges = 0
    /// Times it was seen disagreeing with the negotiated stream range.
    private var layerDisagreements = 0
    private var lastLayerIsHigh: Bool?

    struct Reading {
        var minHeadroom = 1.0
        var maxHeadroom = 1.0
        var headroomChanges = 0
        var layerChanges = 0
        var layerDisagreements = 0
    }

    /// - Parameters:
    ///   - headroom: the current EDR headroom of the screen the stream is on.
    ///   - layerIsHigh: what the display layer's dynamic range reads as now.
    ///   - layerExpected: what the negotiated format says the layer should report.
    func start(headroom: @escaping @MainActor () -> Double,
               layerIsHigh: @escaping @MainActor () -> Bool,
               layerExpected: @escaping @MainActor () -> Bool) {
        stop()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(Self.intervalMilliseconds),
                       repeating: .milliseconds(Self.intervalMilliseconds),
                       leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let value = headroom()
                if value < self.minHeadroom { self.minHeadroom = value }
                if value > self.maxHeadroom { self.maxHeadroom = value }
                if !self.lastHeadroom.isNaN, abs(value - self.lastHeadroom) > 0.01 {
                    self.headroomChanges += 1
                }
                self.lastHeadroom = value

                let isHigh = layerIsHigh()
                if let last = self.lastLayerIsHigh, last != isHigh { self.layerChanges += 1 }
                self.lastLayerIsHigh = isHigh
                if isHigh != layerExpected() { self.layerDisagreements += 1 }
            }
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        reset()
        lastHeadroom = .nan
        lastLayerIsHigh = nil
    }

    /// The last second, then the window starts over. The last-seen values are
    /// deliberately kept across the reset so a change spanning two windows is
    /// still counted once.
    func take() -> Reading {
        defer { reset() }
        return Reading(minHeadroom: minHeadroom.isFinite ? minHeadroom : 1,
                       maxHeadroom: maxHeadroom > 0 ? maxHeadroom : 1,
                       headroomChanges: headroomChanges,
                       layerChanges: layerChanges,
                       layerDisagreements: layerDisagreements)
    }

    private func reset() {
        minHeadroom = .infinity
        maxHeadroom = 0
        headroomChanges = 0
        layerChanges = 0
        layerDisagreements = 0
    }
}

/// One stream's diagnostics, all of it landing in that stream's own
/// `session-<epoch>.log`.
///
/// Three things share the file. The chronological events, always on, from both
/// this app and the C core. The always-on summary, which accumulates each
/// second's sample in memory and at teardown reduces it to one `SES-003` line
/// (median/95th percentile); it costs a few array appends and never touches the
/// disk mid-stream. And the per-second tape, one `[TAPE]` JSON line a second,
/// which along with the main-thread stall probe is off unless Advanced
/// Profiling is on, so a normal stream carries no per-second disk write and no
/// 40 Hz main-thread timer.
///
/// The tape used to be a `session-<epoch>.jsonl` of its own and the summary a
/// `stream-summaries.log`. One file per stream means one thing to open, and the
/// numbers still lift out cleanly because every tape line is marked.
///
/// Medians rather than averages, because one stall during a level load moves an
/// average and says nothing about how the stream felt. The 95th percentile
/// alongside is what says whether the bad moments were bad.
@MainActor
final class StreamDiagnostics {
    /// How many session logs survive a sweep, newest first.
    ///
    /// A count rather than an age, so the folder is bounded no matter how many
    /// streams a day holds. Three is enough to compare a stream against the two
    /// before it, which is what the numbers are usually being read for. Raising
    /// it costs about 85 KB per session.
    nonisolated static let sessionsKept = 3
    /// Seconds with at least this many forwarded input events count as burst. A
    /// held key autorepeats far below it; a moving mouse delivers around 240. It
    /// separates "hand on the input" from everything else.
    private static let burstThreshold = 100

    // MARK: - Launch housekeeping

    /// Keeps the newest ``sessionsKept`` session logs and deletes the rest.
    ///
    /// Run at launch and again as each stream opens its log, so a surplus left
    /// by a crash is collected either way. The app log is not swept here; it is
    /// truncated on every launch.
    ///
    /// - Parameter keeping: how many to leave behind. The stream-open path
    ///   passes one fewer than ``sessionsKept``, because it sweeps *before*
    ///   creating its own file and the new one has to fit inside the budget.
    static func cleanUpOldFiles(keeping: Int = sessionsKept) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: ServalLog.directory, includingPropertiesForKeys: nil) else { return }
        let sessions = files
            .filter { $0.lastPathComponent.hasPrefix("session-") && $0.pathExtension == "log" }
            // Sorted on the epoch in the name, not on a file date, so a copied
            // or touched file still sorts by the stream it came from.
            .compactMap { url -> (URL, Double)? in
                let stem = url.deletingPathExtension().lastPathComponent
                guard let epoch = Double(stem.dropFirst("session-".count)) else { return nil }
                return (url, epoch)
            }
            .sorted { $0.1 > $1.1 }
        for (url, _) in sessions.dropFirst(max(0, keeping)) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - HDR negotiation record

    /// Records everything the HDR-auto decision saw at the moment it decided,
    /// as one `HDR-R01` line in the app log.
    ///
    /// App scope, not session: the decision is taken before the stream it
    /// configures exists. It used to be written twice, once here as JSON and
    /// once to a `negotiations.jsonl` of its own; the file held nothing the log
    /// line did not.
    static func recordNegotiation(_ fields: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        ServalLog.event(.hdrNegotiation, json)
    }

    // MARK: - Per-stream state

    /// This stream's log, `session-<epoch>.log`. The core's own lines route here
    /// while the stream runs, so it reads back in order: RTSP, first frame, IDR
    /// requests, why it ended.
    private let streamLog: DiagnosticsLog
    /// Whether Advanced Profiling is on for this stream.
    ///
    /// This flag, not the presence of a file handle, is what gates the
    /// per-second work. It used to be implicit in `handle != nil`; once the tape
    /// moved into the session log there was no handle left to test, and a gate
    /// that disappears with its plumbing is a gate that stops gating.
    private let profiling: Bool
    /// Non-nil only under Advanced Profiling.
    private let stallProbe: MainThreadStallProbe?

    // Always-on summary accumulation, in memory.
    private var fps: [Double] = []
    private var host: [Double] = []
    private var network: [Double] = []
    private var client: [Double] = []
    private var decode: [Double] = []
    private var queue: [Double] = []
    private var rtt: [Double] = []
    private var jitter: [Double] = []
    private var audioBuffer: [Double] = []
    private var sawAudio = false
    private var lostAudioPackets = 0
    private var audioUnderruns = 0
    private var audioOverruns = 0
    private var audioStarvations = 0
    /// Frames in and out across the whole session. Their ratio is the only
    /// measurement that tells a ring emptied by clock drift from one emptied by
    /// a network burst, and the two want opposite fixes, so it belongs in the
    /// summary rather than only in a tape nobody keeps.
    private var audioFramesWritten = 0
    private var audioFramesPlayed = 0
    private var audioFramesTrimmed = 0
    private var audioPreviousSecondStarved = false
    private var inputAge: [Double] = []
    private var inputWaiting: [Double] = []
    private var inputWorst = 0.0
    private var inputEvents = 0

    var sampleCount: Int { fps.count }

    init(hostName: String, settings: StreamSettings, scope: String, profiling: Bool) {
        // Reserve one slot for the new session file.
        Self.cleanUpOldFiles(keeping: Self.sessionsKept - 1)
        try? FileManager.default.createDirectory(at: ServalLog.directory, withIntermediateDirectories: true)
        let started = Date()
        // Two attempts inside one second (a connect that fails at once, then
        // Reconnect) would share a name, and creating the second file would
        // truncate the first attempt's record of why it failed. Take the next
        // free second instead; the sweep sorts on this number, so order holds.
        var epoch = Int(started.timeIntervalSince1970)
        while FileManager.default.fileExists(
            atPath: ServalLog.directory.appending(path: "session-\(epoch).log").path) {
            epoch += 1
        }
        self.profiling = profiling

        // Always on. Setting it active routes the core's own lines here. A file
        // that can't be created leaves nothing active, so session lines fall
        // back to the app log instead of being dropped.
        let streamLog = DiagnosticsLog()
        let name = "session-\(epoch).log"
        if streamLog.start(at: ServalLog.directory.appending(path: name)) {
            DiagnosticsLog.setActiveStream(streamLog)
        } else {
            ServalLog.failure(.sessionLogFailed,
                              "Could not create \(name); this stream's lines go to serval.log")
        }
        self.streamLog = streamLog

        // Gated on Advanced Profiling: the stall probe and the per-second tape,
        // the measurable-cost half.
        guard profiling else {
            stallProbe = nil
            return
        }
        let probe = MainThreadStallProbe()
        probe.start()
        stallProbe = probe
        writeHeader(hostName: hostName, settings: settings, scope: scope, started: started)
    }

    // MARK: - Sampling

    /// One second's sample: always accumulated for the summary, and written to
    /// the session log as a `[TAPE]` line when profiling is on.
    func record(_ s: StreamStatistics) {
        fps.append(Double(s.framesPerSecond))
        host.append(s.hostMilliseconds)
        network.append(s.networkMilliseconds)
        client.append(s.clientMilliseconds)
        decode.append(s.decodeMilliseconds)
        queue.append(Double(s.queueDepth))
        if let r = s.roundTripMilliseconds { rtt.append(Double(r)) }
        if let j = s.jitterMilliseconds { jitter.append(Double(j)) }
        audioBuffer.append(s.audioBufferMilliseconds)
        if s.audioFramesPlayed > 0 { sawAudio = true }
        lostAudioPackets = max(lostAudioPackets, s.lostAudioPackets)
        audioUnderruns = max(audioUnderruns, s.audioUnderruns)
        audioOverruns = max(audioOverruns, s.audioOverruns)
        audioStarvations += s.audioStarvationsInWindow
        audioFramesTrimmed += s.audioFramesTrimmedInWindow
        // Only seconds clear of a starvation, and clear of the one after it,
        // count toward the clock ratio. A starved second reads less than it was
        // written because it emitted silence instead, and the second after it
        // is where the host's catch-up burst lands, so including either
        // measures the dropout rather than the clocks. Measured: the same
        // session read -432 ppm across everything and +11 ppm across the 123
        // uninterrupted seconds inside it, and only the second number is about
        // crystals.
        if s.audioStarvationsInWindow == 0 && audioPreviousSecondStarved == false {
            audioFramesWritten += s.audioFramesWrittenInWindow
            audioFramesPlayed += s.audioFramesPlayedInWindow
        }
        audioPreviousSecondStarved = s.audioStarvationsInWindow > 0
        if s.inputEventsPerSecond > 0 {
            inputAge.append(s.inputAgeMilliseconds)
            inputWaiting.append(s.inputWaitingMilliseconds)
            inputWorst = max(inputWorst, s.worstInputAgeMilliseconds)
            inputEvents += s.inputEventsPerSecond
        }
        // Skip building the per-second line at all when profiling is off, so a
        // normal stream never allocates the sample dictionary.
        guard profiling else { return }
        appendDetail(s)
    }

    /// The worst main-thread stall since the last sample, or zero when profiling
    /// is off and the probe never ran.
    func takeMainThreadStall() -> Double {
        stallProbe?.take() ?? 0
    }

    /// Writes one coded client event to the stream's chronological log, so it
    /// sits in order with the core's lines.
    func logStreamEvent(_ message: String) {
        streamLog.write(message)
    }

    func close() {
        stallProbe?.stop()
        DiagnosticsLog.setActiveStream(nil)
        streamLog.stop()
    }

    // MARK: - The per-second tape

    private func writeHeader(hostName: String, settings: StreamSettings,
                             scope: String, started: Date) {
        let header: [String: Any] = [
            "header": 1,
            "started": Int(started.timeIntervalSince1970),
            "target": "Desktop",
            "host": hostName,
            "scope": scope,
            "width": settings.width,
            "height": settings.height,
            "fps": settings.fps,
            "bitrateKbps": settings.bitrateKbps,
            "vsync": settings.vSyncEnabled ? 1 : 0,
            "legend": [
                "t": "epoch seconds",
                "ev": "captured mouse-motion events observed this second (NSEvent path, whether or not the router sent them)",
                "msrc": "motion source the router acted on: g GameController, a AppKit. While g, every ev/age/wait/waitW/gapW number describes events the router discarded, so they measure macOS event delivery and not what the host received",
                "gcN": "deltas the GameController handler carried this second, the live path when msrc is g",
                "gcGap": "mean ms between consecutive GameController deltas: the device's delivered report rate, 1.0 at 1000 Hz",
                "gcGapW": "worst ms between consecutive GameController deltas, idle pauses over 100 ms excluded; sitting at one display interval means refresh-burst delivery, not the device's rate",
                "gcWork": "mean ms inside the GameController handler, entry to send returned",
                "gcWorkW": "worst ms inside the GameController handler",
                "nsN": "deltas the AppKit handler carried this second; nonzero only when msrc is a",
                "nsGap": "mean ms between consecutive AppKit deltas",
                "nsGapW": "worst ms between consecutive AppKit deltas, same 100 ms idle cutoff as gcGapW",
                "nsWork": "mean ms inside the AppKit submit path",
                "burst": "1 when ev is at or above \(Self.burstThreshold): a hand is on the input",
                "age": "median mouse-motion age from NSEvent stamp through forwarding ms",
                "ageW": "worst mouse-motion age ms",
                "wait": "mouse-motion ms from NSEvent stamp to Serval's AppKit monitor",
                "waitW": "AppKit-delivery share of the single worst mouse-motion event",
                "stallM": "worst main-thread heartbeat stall ms this second",
                "gapW": "largest gap ms between consecutively observed mouse-motion events",
                "cap": "1 while the pointer was captured (ages only record then)",
                "rel": "1 in relative (Game) pointer mode, 0 in absolute (Desktop)",
                "tr": "motion transports seen this second: o ordinary, n normalized, a absolute, s suspended; more than one letter means the second straddled a change",
                "dW": "motion magnitude of the worst-age event",
                "dSum": "total motion magnitude this second",
                "staleDrop": "motion events this second whose NSEvent stamp was already old on arrival; counted, not dropped, and 16 in one second is the delay-batching bout PERF-002 and PERF-003 split between them",
                "nsDY": "signed sum of the NSEvent mouse deltaY the router acted on this second, positive downward",
                "gcDY": "the same for GameController, after Serval's inversion; both count on the same rule, so the opposite sign to nsDY over a second of real motion means that inversion is backwards",
                "hdrReq": "1 when this session asked the host for HDR",
                "hdrAct": "1 when the arriving frames actually resolve to HDR (PQ)",
                "edr": "the display's current EDR headroom this second",
                "edrLo": "lowest EDR headroom seen this second, watched at 60 Hz",
                "edrHi": "highest EDR headroom seen this second, watched at 60 Hz",
                "edrX": "times the EDR headroom moved this second",
                "layX": "times the layer's own dynamic range changed this second",
                "layBad": "60 Hz reads where the layer's range disagreed with what Serval asked for",
                "pqf": "frames this second that resolved to HDR (PQ)",
                "sdrf": "frames this second that resolved to any SDR shape",
                "tagX": "times the per-frame colour tag changed this second",
                "bitX": "times the core's raw hdrActive bit changed this second",
                "layW": "times Serval wrote the layer's dynamic range this second",
                "mdOk": "HDR metadata reads accepted this second",
                "mdRej": "HDR metadata reads rejected for zero mastering luminance",
                "push": "setHdrMode pushes the host sent this second",
                "vflush": "times the display renderer was found failed and flushed",
                "lumN": "decoded HDR frames whose sparse luma grid was sampled",
                "lumLo": "lowest sampled-frame mean luma code this second, normalized to video range",
                "lumHi": "highest sampled-frame mean luma code this second, normalized to video range",
                "lumSpan": "decoded-picture brightness range inside this second (lumHi minus lumLo)",
                "lumJump": "largest mean-luma change between consecutive sampled frames",
                "lumPulse": "largest median pixel shift when at least 75% of the grid moved one way",
                "lumPulseN": "coherent whole-picture shifts of at least 0.005 this second",
                "lumSkip": "probe samples declined because its one background read was still busy",
                "rtt": "ENet round trip ms", "var": "ENet RTT variance ms",
                "host": "mean host frame ms", "hostW": "worst host frame ms",
                "net": "mean core-reported network reception ms",
                "cli": "mean client frame ms", "cliW": "worst client frame ms",
                "cvN": "valid CVDisplayLink timestamp callbacks this second",
                "cvF": "frames paced against CVDisplayLink this second",
                "cvPer": "mean ms between Core Video output timestamps",
                "cvLead": "mean ms from callback time to Core Video's predicted output time",
                "cvWait": "mean ms a decoded frame waited in the v-sync presenter",
                "cvWaitW": "worst decoded-frame wait in the v-sync presenter",
                "cvLate": "mean ms enqueue ran past the last safe moment for its refresh; on-time frames count zero",
                "cvMiss": "paced frames enqueued after the last safe moment for their refresh",
                "aDep": "audio ring depth ms at this sample",
                "aLo": "shallowest ring depth ms seen at a render pull this second",
                "aHi": "deepest ring depth ms seen at a render pull this second",
                "aStv": "starvation episodes this second (edges, not levels)",
                "aUnd": "short render pulls this second",
                "aIn": "audio frames the producer wrote this second",
                "aOut": "audio frames the render thread read this second",
                "aTrim": "audio frames given back this second to stop the buffer ratcheting",
                "aTgt": "the cushion playback is holding now, ms; grows on a starvation, decays while clean",
                "aDrop": "cumulative packets the ring was too full to hold",
                "aLost": "cumulative packets the network never delivered",
                "q": "deepest renderer stage now, including presenter",
                "qW": "deepest decode or presentation stage this second",
                "drop": "frames dropped this second",
                "fps": "decoded fps", "rfps": "received fps",
                "stall": "cumulative core control-send stalls (took over 10 ms to send)",
                "iqw": "cumulative core input-queue-full warnings",
            ],
        ]
        write(header)
    }

    private func appendDetail(_ s: StreamStatistics) {
        let line: [String: Any] = [
            "t": Int(Date().timeIntervalSince1970),
            "ev": s.inputEventsPerSecond,
            "burst": s.inputEventsPerSecond >= Self.burstThreshold ? 1 : 0,
            "msrc": s.motionSource,
            "gcN": s.motionTiming.gameController.count,
            "gcGap": round2(s.motionTiming.gameController.meanGapMilliseconds),
            "gcGapW": round2(s.motionTiming.gameController.worstGapMilliseconds),
            "gcWork": round2(s.motionTiming.gameController.meanWorkMilliseconds),
            "gcWorkW": round2(s.motionTiming.gameController.worstWorkMilliseconds),
            "nsN": s.motionTiming.appKit.count,
            "nsGap": round2(s.motionTiming.appKit.meanGapMilliseconds),
            "nsGapW": round2(s.motionTiming.appKit.worstGapMilliseconds),
            "nsWork": round2(s.motionTiming.appKit.meanWorkMilliseconds),
            "age": round1(s.inputAgeMilliseconds),
            "ageW": round1(s.worstInputAgeMilliseconds),
            "wait": round1(s.inputWaitingMilliseconds),
            "waitW": round1(s.worstInputWaitingMilliseconds),
            "stallM": round1(s.mainThreadStallMilliseconds),
            "gapW": round1(s.maxDeliveryGapMilliseconds),
            "cap": s.pointerCaptured ? 1 : 0,
            "rel": s.pointerRelative ? 1 : 0,
            "tr": s.pointerTransports,
            "dW": round1(s.worstEventDeltaMagnitude),
            "dSum": round1(s.deltaMagnitudeTotal),
            "staleDrop": s.staleMotionDropped,
            "nsDY": round1(s.appKitDeltaYSum),
            "gcDY": round1(s.gameControllerDeltaYSum),
            "hdrReq": s.hdrRequested ? 1 : 0,
            "hdrAct": s.hdrActive ? 1 : 0,
            "edr": round1(s.edrHeadroom),
            "edrLo": round1(s.edrHeadroomMin),
            "edrHi": round1(s.edrHeadroomMax),
            "edrX": s.edrHeadroomChanges,
            "layX": s.layerRangeChanges,
            "layBad": s.layerRangeDisagreements,
            "pqf": s.color.pqFrames,
            "sdrf": s.color.sdrFrames,
            "tagX": s.color.tagChanges,
            "bitX": s.color.hdrBitChanges,
            "layW": s.color.layerWrites,
            "mdOk": s.color.metadataAccepted,
            "mdRej": s.color.metadataRejected,
            "push": s.color.hostPushes,
            "vflush": s.color.rendererFlushes,
            "lumN": s.color.lumaSamples,
            "lumLo": round4(s.color.lumaMeanMin),
            "lumHi": round4(s.color.lumaMeanMax),
            "lumSpan": round4(s.color.lumaMeanMax - s.color.lumaMeanMin),
            "lumJump": round4(s.color.lumaMaxJump),
            "lumPulse": round4(s.color.lumaMaxPulse),
            "lumPulseN": s.color.lumaPulseCount,
            "lumSkip": s.color.lumaSamplesSkipped,
            "rtt": s.roundTripMilliseconds.map(Int.init) ?? -1,
            "var": s.jitterMilliseconds.map(Int.init) ?? -1,
            "host": round1(s.hostMilliseconds),
            "hostW": round1(s.worstHostMilliseconds),
            "net": round1(s.networkMilliseconds),
            "cli": round1(s.clientMilliseconds),
            "cliW": round1(s.worstClientMilliseconds),
            "cvN": s.cvDisplayLinkCallbacks,
            "cvF": s.cvPacedFrames,
            "cvPer": round1(s.cvDisplayPeriodMilliseconds),
            "cvLead": round1(s.cvCallbackLeadMilliseconds),
            "cvWait": round1(s.cvPacerWaitMilliseconds),
            "cvWaitW": round1(s.cvWorstPacerWaitMilliseconds),
            "cvLate": round1(s.cvPresentationLateMilliseconds),
            "cvMiss": s.cvLateFrames,
            "aDep": round1(s.audioBufferMilliseconds),
            "aLo": round1(s.audioBufferMinMilliseconds),
            "aHi": round1(s.audioBufferMaxMilliseconds),
            "aStv": s.audioStarvationsInWindow,
            "aUnd": s.audioUnderrunsInWindow,
            "aIn": s.audioFramesWrittenInWindow,
            "aOut": s.audioFramesPlayedInWindow,
            "aTrim": s.audioFramesTrimmedInWindow,
            "aTgt": round1(s.audioBufferTargetMilliseconds),
            "aDrop": s.audioOverruns,
            "aLost": s.lostAudioPackets,
            "q": s.queueDepth,
            "qW": s.worstQueueDepth,
            "drop": s.droppedFrames,
            "fps": s.framesPerSecond,
            "rfps": s.receivedFramesPerSecond,
            "stall": s.controlSendStalls,
            "iqw": s.inputQueueWarnings,
        ]
        write(line)
    }

    /// One tape line into the session log, alongside the chronological events.
    ///
    /// `[TAPE]` marks it so the numbers can be lifted back out on their own:
    ///
    /// ```
    /// grep '\[TAPE\]' session-<epoch>.log | sed 's/.*\[TAPE\] //' | jq
    /// ```
    ///
    /// The collapse in ``DiagnosticsLog`` cannot swallow one of these: every
    /// line carries `t`, the epoch second, so no two are ever identical.
    private func write(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        streamLog.write("[TAPE] " + json)
    }

    private func round1(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    /// Two places for the motion-path timings. A 1,000 Hz mouse reports every
    /// 1.0 ms and the handler costs a fraction of that, so `round1` would show
    /// both as 0.0 and hide the whole measurement.
    private func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    private func round4(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }

    // MARK: - Summary

    private static func settled(_ values: [Double]) -> [Double] {
        values.count > 2 ? Array(values.dropFirst()) : values
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = settled(values).sorted()
        guard !sorted.isEmpty else { return 0 }
        let rank = p * Double(sorted.count - 1)
        let low = Int(rank.rounded(.down))
        let high = Int(rank.rounded(.up))
        if low == high { return sorted[low] }
        return sorted[low] + (sorted[high] - sorted[low]) * (rank - Double(low))
    }

    private static func format(_ value: Double, places: Int = 1) -> String {
        String(format: "%.\(places)f", value)
    }

    static func occupancyDrift(_ values: [Double]) -> Double {
        let series = settled(values)
        let eighth = series.count / 8
        guard eighth >= 1 else { return 0 }
        let first = Array(series.prefix(eighth)).sorted()
        let last = Array(series.suffix(eighth)).sorted()
        return median(last) - median(first)
    }

    private static func median(_ sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) / 2
    }

    /// One line per session in a shape a script can parse without guessing.
    func summary(host hostName: String, settings: StreamSettings,
                 scope: NetworkScope, bitrateScope: NetworkScope,
                 bitrateIsAutomatic: Bool,
                 duration: Duration) -> String {
        func stat(_ values: [Double], places: Int = 1) -> String {
            "\(Self.format(Self.percentile(values, 0.5), places: places))/\(Self.format(Self.percentile(values, 0.95), places: places))"
        }
        let seconds = Double(duration.components.seconds)
        let audio = sawAudio ? Self.format(Self.percentile(audioBuffer, 0.5)) : "silent"
        let audioDrift = sawAudio ? Self.format(Self.occupancyDrift(audioBuffer)) : "silent"
        return [
            "SUMMARY",
            "target=Desktop",
            "host=\(hostName.replacingOccurrences(of: " ", with: "_"))",
            "scope=\(scope.rawValue)",
            "requested=\(settings.width)x\(settings.height)@\(settings.fps)",
            "bitrate=\(settings.bitrateKbps)",
            "hdr=\(settings.requestsHDR ? 1 : 0)",
            "yuv444=\(settings.supportedVideoFormats.isSubset(of: .anyYUV444) ? 1 : 0)",
            "vsync=\(settings.vSyncEnabled ? 1 : 0)",
            "cap=\(bitrateScope == .remote && bitrateIsAutomatic ? "remote" : "none")",
            "seconds=\(Self.format(seconds, places: 0))",
            "samples=\(Self.settled(fps).count)",
            "fps=\(stat(fps, places: 0))",
            "hostms=\(stat(host))",
            "netms=\(stat(network))",
            "clientms=\(stat(client))",
            "decodems=\(stat(decode, places: 2))",
            "queue=\(stat(queue, places: 0))",
            "rttms=\(stat(rtt, places: 0))",
            "jitterms=\(stat(jitter, places: 0))",
            "jittermax=\(Self.format(Self.settled(jitter).max() ?? 0, places: 0))",
            "audioms=\(audio)",
            "audiolost=\(lostAudioPackets)",
            "audiodriftms=\(audioDrift)",
            "audiounder=\(audioUnderruns)",
            "audiostarve=\(audioStarvations)",
            "audiotrim=\(audioFramesTrimmed)",
            "audioover=\(audioOverruns)",
            // Clean seconds only, so this is about the two clocks rather than
            // about the dropouts. Positive means the render thread read more than the host sent, so
            // the ring walks empty; negative means it walks full. Roughly
            // +-20 ppm is two crystals being two crystals, and the underruns
            // are somebody else's fault. Past that it is drift and wants a
            // resampler, not a bigger buffer.
            "audioppm=\(audioFramesWritten > 0 ? Self.format((Double(audioFramesPlayed) / Double(audioFramesWritten) - 1) * 1_000_000, places: 0) : "none")",
            "audioframes=\(audioFramesWritten)/\(audioFramesPlayed)",
            "inputms=\(inputAge.isEmpty ? "none" : stat(inputAge, places: 2))",
            "inputevents=\(inputEvents)",
            "inputwaitms=\(inputWaiting.isEmpty ? "none" : stat(inputWaiting, places: 2))",
            "inputmax=\(Self.format(inputWorst, places: 1))",
        ].joined(separator: " ")
    }
}

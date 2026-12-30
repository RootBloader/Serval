# Debugging

Every line Serval logs carries a code. This maps each code to what it means and
the symbol that writes it.

## The logs

Open Settings > Stream and click **Open Logs Folder** under Diagnostics, or go to:

```text
~/Library/Containers/com.rootbloader.serval/Data/Library/Application Support/Serval/Diagnostics/
  serval.log            this launch: discovery, pairing, commands, one summary per stream
  session-<epoch>.log   one stream attempt; the newest three are kept
```

`serval.log` is truncated at each launch. A session log opens when an attempt
starts talking to the host and closes after the core and the Wi-Fi radio have
been handed back, so its teardown is in it.

The Crate drive extension keeps its own log (mounts, what the drive holds,
failed reads with errno):
`~/Library/Containers/com.rootbloader.serval.CrateFS/Data/tmp/crate-drive.log`.

Caracal's log is `C:\Program Files\Caracal\config\sunshine.log` on the host.

## Reading a line

```text
23:41:07.882 [SES-001] Desktop on GAME-PC, 2560x1664@60 at 50 Mbps, connected 3120 ms after the request
23:41:09.204 [AUD-004] ERROR: The audio engine would not start, so this stream has no sound: ...
23:41:12.663 (previous line repeated 47 more times)
23:41:13.001 [TAPE] {"cli":4.2,"fps":60,"t":1785134473, ...}
```

- Local time, then the code. `ERROR:` marks a failure.
- Identical consecutive lines collapse into a repeat note.
- `[TAPE]` lines are the per-second measurements, Advanced Profiling only. The
  first is a header whose `legend` names every field:
  `grep '\[TAPE\]' session-*.log | sed 's/.*\[TAPE\] //' | jq`

## Advanced Profiling

Off, the logs hold key events: starts, ends, failures, timings of host
requests, and state changes worth knowing. On (Settings > Stream, or
`serval-ctl.sh configure profiling=1`, from the next stream) they also get:

- `[TAPE]` per-second lines and the main-thread stall probe.
- The core's connection stages, ports & buffer sizes (`CORE-002`).
- `HDR-T01`, `CUR-010`, `AUD-012`, `AUD-013`, `SES-006`,
  `INP-001`, and the `WIN-001` ordering and Mission Control lines.
- Core Video timing (`cv*` tape fields): `cvPer` refresh interval, `cvLead`
  time from callback to predicted output, `cvWait` and `cvWaitW` mean and worst
  time a frame waited for its refresh. A frame is booked for one refresh's
  slot, which stops taking frames 0.15 ms before the next refresh. `cvLate` is
  the mean time frames were handed over past that moment, with on-time frames
  counted as zero, & `cvMiss` counts the frames handed over after it. A
  `cvWait` anywhere from 0 to `cvPer` is normal, because it follows when
  frames arrive within a refresh. Rising `cvMiss` with `cvLate` means missed
  refreshes. That moment is computed from the display link, so a low `cvMiss`
  doesn't prove macOS showed every frame. The Hitches instrument does.

### What a screen update costs

`Scripts/element-cost.py` reads what each screen update takes, in ms of the
graphics chip & ms of processor time, from whatever is running. It changes
nothing. Two live streams never draw the same frames, so compare builds on the
saved clip, which needs no host:

```bash
Scripts/serval-ctl.sh configure profiling=1
Scripts/serval-ctl.sh record seconds=5    # once, while a stream runs
Scripts/serval-ctl.sh stop
Scripts/serval-ctl.sh replay fullscreen=1
Scripts/element-cost.py
```

A clip has no network or audio, so measure receiving packets & playing sound on
a live stream. Settings > Stream has a Delete Clip button while a clip is saved.

Read updates a second first. A 240 Hz display that updates 120 times a second
shows half the frames, however cheap each one is.

### Following one frame

The renderer marks every step for Instruments' Points of Interest, & each mark's
signpost ID is the frame number: `receive` (an event whose message is how long
the packets took to arrive), `submit`, `decode` (handing the frame to
VideoToolbox), `output` (the decoded picture coming back) and `enqueue` (handing
it to the display layer). The gap between `decode` & `output` is the decoder.

## Which file a code lands in

Each code is `app` or `session` scope (`DiagnosticCode.scope`). A session log
holds only session codes. `serval.log` holds app codes **and** any session
code written while no session log was open, which is how a Connect that fails
before `SES-004` still leaves a record.

## A connect, in order

| Order | Code | File | Means |
|---|---|---|---|
| 1 | `SES-007` | app | Connect pressed |
| 2 | `SES-007` | app | waited for the previous stream's teardown (only if it was still running) |
| 3 | `HOST-017` | app | the address that answered the launch probe, and how fast |
| 4 | `SES-007` | app | serverinfo answer, and whether Serval resumes, stops the old session first, or launches fresh |
| 5 | `SES-004` | session | the attempt: size, rate, bitrate, scope, display and how it was picked |
| 6 | `SES-007` | session | launch or resume answered, with the time |
| 7 | `CORE-001`, `VID-020`, `AUD-005` | session | core attached, video and audio agreed |
| 8 | `SES-001` | session | streaming, with the time since the request |
| 9 | `SES-002`/`SES-020` | session | the end |
| 10 | `SES-003` | both | the measurement summary |

No `HOST-017` and a `SES-040` in `serval.log` means no address answered.
`SES-004` without `CORE-001` means the launch failed; the `SES-040` says why
and after how long. `SES-030` means the host still reports a session.

## APP

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `APP-001` | Launched, with version and build. A second line says whether `input.unsyncedEvents` is on | `ServalLog.onLaunch` | app |

The second line reads `input.unsyncedEvents on: NSApplicationUpdateCycleEnabled=false`.
AppKit hands an app built with the macOS 26 SDK or later its `mouseMoved` &
`mouseDragged` events once per refresh of the main display, 16.7 ms apart at
60 Hz. On, which is the default, Serval registers that AppKit key as false
before `NSApplication` exists, & the events stop waiting for the refresh. The
switch is read once per launch:

```bash
defaults write com.rootbloader.serval input.unsyncedEvents -bool false
defaults delete com.rootbloader.serval input.unsyncedEvents
```

Off, the line reads `off` & the value AppKit finds for the key, `unset` unless
`NSApplicationUpdateCycleEnabled` was written with `defaults write` itself. A
tape's header gives the same answer as `unsyncedEvents`, 1 or 0.

## SES, one stream attempt

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `SES-004` | The attempt began: size, rate, bitrate, scope, `display=<name> (<window\|pinned\|fallback>)`, resume, whether it was recovered from disk | `StreamController.openSessionLog` | session |
| `SES-001` | Streaming, with ms since the launch request | `StreamController.startSamplingStatistics` | session |
| `SES-002` | Stopped here, with why; also a launch answered after Stop, whose session is closed | `StreamController.stop`, `.closeLateSession`, `.watchForSleep` | session |
| `SES-003` | Measurement summary (also copied into the session log) | `StreamController.logSessionSummary` | app |
| `SES-005` | The session reported an unsupported audio configuration | `StreamController.handle`, `.log` | session |
| `SES-006` | Stream window attached. Profiling only | `StreamController.attach(window:provider:)` | session |
| `SES-007` | Host request timing and decisions: Connect, teardown wait, serverinfo and the resume/launch choice, launch/resume answered, cancel answered/failed/not answered within 1.5 s, session closed after cancel, start interrupted by Stop | `AppModel.stream(on:)`, `.prepareLaunch`, `StreamController.begin`, `.start`, `.closeHostSession`, `.waitForHostToBecomeIdle` | session |
| `SES-020` | The host ended the stream, it stopped answering, or the connection failed at a stage | `StreamController.handle`, `.terminated` and `.stageFailed` | session |
| `SES-030` | The host still reports a session after cancel, or stopped answering while it closed | `StreamController.waitForHostToBecomeIdle`, `.start` | session |
| `SES-040` | The start failed, with ms since the request; or no address answered | `StreamController.start`, `.begin` | session |
| `SES-050` | `open-sessions.json` could not be read or written | `OpenSessionStore` | app |
| `SES-060` | A Connect arrived while another was still connecting | `AppModel.stream(on:)` | app |
| `SES-070` | `session-summary.json` could not be read or written | `SessionSummaryStore` | app |

`open-sessions.json` (beside `hosts.json`) lists the hosts holding a session
this Mac started, so a relaunch after a crash can rejoin it; such a resume says
"recovered from disk" in `SES-004`. `session-summary.json` is the latest
attempt's outcome, ending and summary, read by Get Diagnostics' Latest
attempt summary; it survives a relaunch and covers failed connects.

A cancel "not answered within 1.5 s" may still have arrived. Stop never waits
longer, and a launch that answers after Stop logs `SES-002` and cancels again.

## NET

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `NET-010` | The host reports a poor connection, and when it recovers | `StreamController.handle`, `.statusUpdate` | session |
| `NET-011` | A burst of video loss ended: unrecoverable frames, reference invalidations, keyframe requests, duration | `StreamController.trackLossEpisode` | session |
| `NET-020` | The host stopped acknowledging the control stream, and started again | `StreamController.handle` | session |
| `NET-040` | Wi-Fi in use with Ethernet connected | `StreamController.warnIfWifiBesideEthernet` | session |

`NET-020` pairs mark how long the picture was frozen. The core reports silence
after 1 s and drops the connection at 5 s, so an unpaired `NET-020` followed by
`SES-020` is a drop.

## PERF, the performance warning

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `PERF-001` | The host or link: encode average over 15 ms, or the core reports loss | `StreamController.evaluatePerformanceWarning` | session |
| `PERF-002` | This Mac can't keep up; names the term that tripped (VideoToolbox handoff, frame wait, main-thread stall) | same | session |
| `PERF-003` | Mouse motion arrived batched while the rest of the Mac kept up | same | session |

All three come from the 1 Hz sampler and share a 20-second cooldown. `PERF-001`
and `PERF-002` need two samples in a row. `PERF-003` can't fire in a stream's
first five samples, and a batch within five seconds of a saturated sample is
reported as `PERF-002` instead, since a busy WindowServer batches every app's
events. So `PERF-003` with no `PERF-002` in the session is a genuine
polling-rate problem; otherwise read `staleDrop`, `cli` and `stallM` in the
tape.

## HDR and colour

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `HDR-R01` | The HDR-auto decision and its inputs, including `screen` and `screenSource` | `StreamDiagnostics.recordNegotiation` | app |
| `HDR-T01` | Colour-path change inside a stream. Profiling only | `StreamController.logColorEvents` | session |
| `HDR-P01` | The host pushed an HDR mode change | `VideoToolboxRenderer` | session |
| `HDR-P02` | The display peak sent with the launch, or that it isn't known yet | `StreamController.displayPeakNits` | session |
| `HDR-P03` | The SDR white level sent with the launch, & where it came from | `StreamController.start` | session |
| `HDR-M01` | HDR mastering metadata accepted (and after how many rejected reads) | `VideoToolboxRenderer` | session |
| `HDR-M02` | Metadata rejected for zero mastering luminance; once per run of rejections, retried each second | `VideoToolboxRenderer` | session |

`HDR-P03` is the Windows SDR brightness Caracal Color sent with the launch or
resume request. A display that isn't built in gets a fixed 203 nits, the PQ
level macOS shows at SDR white there at every brightness. Windows takes steps
of 4, so the host logs 204.

A built-in panel shows 203 nits at white only while its own white is at or
under 203 nits. On one 500-nit panel a 203-nit grey showed at 1.02 of white
with the panel at 39 nits, 0.773 at 236 nits & 0.539 at 504 nits. So it gets
the larger of 203 & its own white, up to 480, & the line gives the white that
was read: `IOMFBBrightnessLevel` on the panel's `IOMobileFramebuffer` service
in the I/O Registry, in 16.16 fixed point (15487252 is 236 nits). A white that
can't be read, or is outside 2 to 2000 nits, sends 203. The level is read when
the stream starts & doesn't follow a brightness change during the stream.

`HDR-R01`'s `sdrWhiteNits` is the same level, worked out when the HDR decision
was made. 0 means Caracal Color is off or the HDR setting is off.
`stream.hdrReferenceWhiteNits` (80 to 480, no UI) overrides it on every
display, & `HDR-P03` then says the level came from the override:

```bash
defaults write com.rootbloader.serval stream.hdrReferenceWhiteNits -int 200
defaults delete com.rootbloader.serval stream.hdrReferenceWhiteNits
```

`HDR-P02` is the display peak sent with the same request, & only when a white
level is sent. Its line names one of four sources:

- `the monitor's own report`: a monitor gives its peak in its EDID, & macOS
  keeps it in the I/O Registry as `DisplayAttributes` > `Luminance` > `Max`.
  One 1000-nit monitor reports 993 nits. It doesn't move with brightness.
- `the built-in backlight's calibration`: `lMaxProduct` in the backlight's
  `backlight-calibration-parameters`, 525 nits for one 500-nit panel. It's used
  only for a built-in panel whose potential HDR headroom is 2.1x or less. A
  panel with more shows HDR above its SDR maximum, & which of the two levels
  `lMaxProduct` holds there hasn't been measured.
- `headroom N.NN, the fallback`: every other HDR display gets its HDR headroom
  times 203, at its current brightness. Serval puts one black HDR point on
  screen and waits up to 400 ms for the headroom to settle. A built-in display
  takes about two seconds, and a window that's covered never raises it from its
  resting 1.2. In both cases Serval sends what the last HDR stream reached,
  kept per display in `stream.settledHeadroom`.
- `a display in SDR`: 203 nits, because nothing above SDR white fits there.

`display peak not known yet, leaving the host's default` means the headroom
didn't settle & no earlier stream left one.

The host clamps the peak to 400 to 2000 nits, and the virtual display keeps it
until the stream ends. Turning the brightness up during a stream lowers the
headroom, & macOS scales the picture to fit, as it does for its own HDR video.

macOS doesn't tell a running app that HDR was switched off for a display, so
Serval goes on asking for HDR there until it's restarted. White and everything
under it stay right. macOS fits highlights above white into SDR itself.

## HOST, discovery and reachability

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `HOST-010` | No address on record answered, or none stored | `AppModel.refresh` | app |
| `HOST-011` | One address didn't answer over TLS, with the reason (on the way down only) | `AppModel.refresh` | app |
| `HOST-012` | No address answered over TLS; lists what was tried; also a launch probe that got no answer | `AppModel.refresh`, `.prepareLaunch` | app |
| `HOST-013` | An address refused an unpinned TLS connection too | `AppModel.refresh` | app |
| `HOST-014` | Answers TLS but the stored certificate no longer matches; re-pair | `AppModel.refresh` | app |
| `HOST-015` | Answers with a different Caracal protocol version | `AppModel.refresh` | app |
| `HOST-016` | This Mac's network path changed (old -> new interfaces); every host is asked again at every address. Or it has no network, & hosts keep their status for 10 seconds | `AppModel.noteClientPath` | app |
| `HOST-017` | A failing or unchecked host answered: address, scope, ms. Also the address a Connect settled on | `AppModel.refresh`, `.prepareLaunch` | app |
| `HOST-018` | A different PC answered at an address this host used to have; the answer was ignored & the pairing kept | `AppModel.refresh` | app |
| `HOST-020` | macOS denied local network access, to a probe or to the Bonjour browse | `AppModel`, `BonjourSession` | app |
| `HOST-021` | The system's Bonjour service dropped the browse; it's reopened after 1 to 10 seconds | `BonjourSession` | app |
| `HOST-022` | The Discoverable or Not answering list changed: what each holds now | `AppModel` | app |
| `HOST-040` | Pairing failed | `AppModel.beginPairing` | app |
| `HOST-041` | Pairing succeeded | `AppModel.beginPairing` | app |
| `HOST-050` | A paired host no longer knows this Mac (usually a reinstall) | `AppModel.unpair` | app |
| `HOST-051` | Removing a host also took this Mac off the host's paired devices, or says why it couldn't | `AppModel.remove` | app |
| `HOST-060` | Unpaired stored hosts dropped | `HostStore` | app |
| `HOST-061` | A stored host's addresses changed to match what it advertises: what it advertises, then what's on record | `HostStore` | app |
| `HOST-062` | Two paired records were one machine; the older kept | `HostStore` | app |
| `HOST-070` | Client identity ready | `AppModel` | app |
| `HOST-071` | Client identity could not be loaded or created | `AppModel` | app |
| `HOST-090` | Wake-on-LAN packets sent | `AppModel.wake` | app |
| `HOST-091` | A wake packet could not be sent | `AppModel.wake` | app |

## PAIR

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `PAIR-001` | A pairing attempt began | `AppModel.beginPairing` | app |
| `PAIR-010` | One request or response of the exchange, as JSON. Debug builds only | `PairingTranscript.record` | app |

## VID

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `VID-001` | A paced display sample could not be created | `VideoToolboxRenderer` | session |
| `VID-002` | The paced display renderer failed and was flushed | `VideoToolboxRenderer` | session |
| `VID-010` | No display link for a display; using all displays | `VideoToolboxRenderer.makeLink` | session |
| `VID-011` | No display link at all | same | session |
| `VID-012` | The display-link callback could not be set | same | session |
| `VID-013` | The display link would not start | `VideoToolboxRenderer.startLinkLocked` | session |
| `VID-020` | The video format the core settled on | `SessionBridge` | session |

## AUD

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `AUD-001` | The host's Opus configuration isn't playable | `AudioEngineRenderer.setup` | session |
| `AUD-002` | Core Audio has no format for that channel count and rate | same | session |
| `AUD-003` | No Opus decoder | same | session |
| `AUD-004` | The engine would not start: no sound (also on a mid-stream rebuild, which retries 0.5, 1 and 2 s later, so up to four lines) | `AudioEngineRenderer.buildGraph` | session |
| `AUD-005` | Route and format settled: content, source node and device rates | `AudioEngineRenderer.start` | session |
| `AUD-006` | Caracal Chat microphone started, with the device and the rate and channels it gives | `MicrophoneStream.start` | session |
| `AUD-007` | Microphone stopped: packets sent, frames dropped, peak when profiling | `MicrophoneStream.stop` | session |
| `AUD-008` | The microphone could not start; says which gate refused (entitlement, permission, format, device) | `MicrophoneStream.start`, `StreamController.startMicrophone` | session |
| `AUD-010` | The chosen microphone was absent; using the default | `MicrophoneStream.start` | session |
| `AUD-011` | Xbox 360 voice effect switched | `MicrophoneStream.setEffectEnabled` | session |
| `AUD-012` | The microphone heard sound above about -40 dBFS, once. Profiling only | `MicrophoneStream.drain` | session |
| `AUD-013` | Microphone permission state and why a start stopped short. Profiling only, except when macOS is about to ask | `StreamController.startMicrophone` | session |
| `AUD-014` | The input device or its format changed; capture reopened. Names the device and format before and after | `MicrophoneCapture.rebuild` | session |
| `AUD-015` | Capture could not be reopened; the mic is off for this stream | `MicrophoneCapture.reportLoss` | session |
| `AUD-016` | Output hardware changed; playback rebuilt at the new rate | `AudioEngineRenderer.rebuild` | session |

A 48 kHz stream resampled to a 44.1 kHz device is normal. A stream that goes
silent with no error is an output device that changed without `AUD-016`.
Opening a Bluetooth headset's microphone switches it to the voice profile, so
`AUD-016` a second after `AUD-006`, at a lower rate, is expected.

`AUD-014` with the same device and format on both sides means the device was
unplugged and plugged back in, or its input unit was found stopped when a
device or format changed. Nothing reports the stop itself, so a microphone that
goes quiet can stay that way until the next change. Starting the microphone
doesn't cause an `AUD-014`.

Nothing about the microphone can end a stream. `AUD-007` with packets sent and
no `AUD-012` (profiling on) means macOS delivered silence. Frames dropped
climbing with packets flat means the encoder rejected audio; both flat means
nothing was captured.

## INP and CUR

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `INP-001` | A mouse-motion event took over 12 ms to reach the core, split before and inside Serval. Profiling only | `StreamInputController.recordAge` | session |
| `INP-002` | An editing chord fired while another was still held | `StreamInputController.handleEditingShortcut` | session |
| `INP-020` | Global hotkeys could not be disabled for capture | `StreamInputController` | session |
| `INP-021` | Global hotkeys could not be restored | `StreamInputController` | session |
| `INP-030` | A mouse connected or disconnected for raw deltas (each once per stream), with the count delivering | `GCMouseSource.attach`, `.detach` | session |
| `INP-031` | The stream's display refreshes faster than the main display, so mouse events arrive at the slower rate. Only in a launch with `input.unsyncedEvents` off | `StreamController.checkMouseInputGating` | session |
| `INP-032` | Pointer motion changed source or unit inside one capture: from, to & the reason. A GameController handover adds how late the main thread was & both sources' counts | `StreamInputController.logMotionSwitch` | session |
| `INP-040` | A controller motor could not be prepared: locality, step, error | `PreparedHapticMotor.init` | session |
| `CUR-001` | A cursor-sync acquire went unacknowledged | `StreamInputController` | session |
| `CUR-010` | Cursor-sync trace. Profiling only | `StreamController.sampleStatistics` | session |

Two `INP-030` mice is normal (trackpad and mouse). `INP-031`'s fix is a macOS
display setting, named in its toast, or turning `input.unsyncedEvents` back on
(see [APP](#app)). A wired Xbox pad never rumbles and never
logs `INP-040`: macOS's USB driver drops rumble; over Bluetooth it works.

`INP-032` reads `pointer motion <from>-><to> reason=<why>`. The names say what
motion goes out as. `gamecontroller` & `macos` are device counts in the
relative packet, read from GameController's handler or from macOS mouse
events. `desktop` is macOS-accelerated points over the viewport, which Cursor
Sync uses on a visible Windows desktop. `absolute` is the cursor's position.
The first of them in a capture isn't logged, so no line means no switch.

| `reason=` | Meaning | Other fields |
|---|---|---|
| `gamecontroller-silent` | GameController listed a mouse & delivered nothing while macOS reported movement | `span-ms`: how much movement proved it, 100 or a little over. `macos-samples`: events in that span. `gc-deltas=0/N`: deltas in the span over deltas all session. `carried=(x,y)`: that movement in counts, sent as one delta |
| `gamecontroller-delivering` | It delivered again for 50 ms without a pause | `gc-deltas=n/N`: since the fallback, over all session. `span-ms`: how long it had been delivering. `macos-samples`: events sent meanwhile |
| `mouse-list` | A GameController mouse appeared or went away during the capture; `INP-030` is beside it | |
| `host-cursor-visible` | The host cursor became visible & free, so Cursor Sync moved to the desktop | `held-ms`: how long the switch waited for a movement or a drag to end |
| `host-cursor-` & any of `hidden`, `clipped`, `fullscreen`, `suppressed`, `disabled`, joined by `+` | A game took the cursor, or the host turned handoff off. Never held for a movement | `held-ms` after a drag |
| `host-cursor-unknown`, `host-cursor-restricted`, `ownership`, `cursor-sync-off` | Cursor Sync has no current host state, has one with none of those flags set, doesn't hold the cursor, or was turned off | |
| `pointer-mode` | The pointer mode setting or its override chord | |

`main-late-ms` is how long the event that decided a GameController handover
waited for the main thread. A `gamecontroller-silent` line while the mouse was
working is a misfire, & that number says how far behind the main thread was
when it happened. `since-movement-ms` is how long before the switch the last
motion event happened. Under 50 means the switch landed in the middle of a
movement, which only a switch toward the game should.

## CLIP and CRT, clipboard and Crate

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `CLIP-001` | Clipboard sharing opened | `StreamClipboardCoordinator.start` | session |
| `CLIP-002` | Clipboard sharing closed | `StreamClipboardCoordinator.stop` | session |
| `CLIP-010` | A Mac item reached Windows; also notes such as skipped symlinks or a file copy ignored with Crate off | `StreamClipboardCoordinator`, `CrateHeldTree` | session |
| `CLIP-011` | A Mac item did not reach Windows | `StreamClipboardCoordinator`, `CrateHeldTree` | session |
| `CLIP-012` | Another Apple device's Universal Clipboard promise, left unread | `StreamClipboardCoordinator.sampleClipboard` | session |
| `CLIP-020` | A Windows item was applied here | `StreamClipboardCoordinator.receive` | session |
| `CLIP-021` | Polling for Windows items stopped, with why | `StreamClipboardCoordinator.runPolling` | session |
| `CLIP-030` | A paste waited for its item to arrive | `StreamClipboardCoordinator.requestPaste` | session |
| `CRT-001` | Crate: the drive's launch, enable, mount, arm, offers and pastes, and every failed request with its reason | `CrateDrive`, `CrateDriveServer`, `CrateTransfer`, `CrateHeldFile`, `CrateHeldTree`, `NvHTTPClient` | session |

No line carries clipboard contents: only direction, kind, bytes, sequence,
outcome and time.

- `CLIP-011` "gave up after N attempts": the host isn't answering. "host
  declined": another Windows process held the clipboard.
- `CLIP-021` "refused": this Mac isn't the streaming client, or nothing is
  streaming.
- `CLIP-012`: a copy on a nearby iPhone or iPad. Serval leaves it unread, so it
  isn't fetched or sent until a paste in the stream asks (`CLIP-030`).
- `CRT-001` "settled at N of M entries" is a repeat paste that found part of
  the folder already there, not a failure.
- `CRT-001` "would not mount" names the error chain once per launch. After any
  build, `extensionKit error 2` over `RBSServiceErrorDomain 1 "Client not
  authorized"` has meant FSKit launched a stray copy of the extension, such as
  one inside an old `.xcarchive`; `log show --predicate 'process ==
  "fskit_agent"'` shows the path it tried. "from another copy at" names the
  copy macOS has registered. Delete it & restart: `fskit_agent` can keep
  trying a deleted copy until then.
- `CRT-001` "won't unmount": a drive mounted by 1.13.2 or older. Newer ones end
  with Serval & log "exiting so macOS unmounts the drive" to
  `~/Library/Containers/com.rootbloader.serval.CrateFS/Data/tmp/crate-drive.log`.

## CORE

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `CORE-001` | The core's log sink attached | `ServalCoreLog.install` | session |
| `CORE-002` | A line from moonlight-common-c | `ServalCoreLog.write` | session |

Written from the core's threads by enqueueing only.
`Core/Sources/CServalLog/ServalLog.c` drops the per-frame loss-recovery lines
before formatting them, profiling on or off, & counts them for `NET-011`. With
profiling off it also drops stage `done` pairs (a failed stage prints as one
line, "Starting RTSP handshake... failed: 5") and port and buffer lines. First
packets, termination reasons, control-stream silence and every failure always
pass.

## FAST, WiFi FastLane

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `FAST-001` | `awdl0` down for a Wi-Fi stream | `AWDLSuppression` | session |
| `FAST-002` | The helper didn't bring it down | `AWDLSuppression` | session |
| `FAST-003` | `awdl0` back up after the stream | `AWDLSuppression` | session |
| `FAST-004` | The restore went unconfirmed after one retry; it stays pending | `AWDLSuppression` | session |
| `FAST-005` | The helper didn't answer in time | `AWDLSuppression` | session |
| `FAST-006` | The XPC call failed | `AWDLSuppression` | session |
| `FAST-007` | A Wi-Fi stream started with WiFi FastLane off | `StreamController.warnIfFastLaneDisabled` | session |
| `FAST-010` | Helper registered | `ExtensionsSettings` | app |
| `FAST-011` | Register threw but the service reads installed | `ExtensionsSettings` | app |
| `FAST-012` | Register failed | `ExtensionsSettings` | app |
| `FAST-013` | Helper unregistered | `ExtensionsSettings` | app |
| `FAST-014` | Unregister threw but the service is gone | `ExtensionsSettings` | app |
| `FAST-015` | Unregister failed | `ExtensionsSettings` | app |
| `FAST-016` | Registered and approved but the helper doesn't answer | `FastlaneStatus.confirmReachable` | app |

For `FAST-016`, `launchctl print system/com.rootbloader.serval.WiFiFastlane`
shows why. `last exit code = 78: EX_CONFIG` with an empty `cdhash` list means
launchd rejected an ad-hoc signed helper; rebuild with the team identity
(`codesign -dvvv .../ServalWiFiFastlaneHelper` must show the team and
`flags=0x10000(runtime)`).

The helper runs only while Serval does. It logs "no Serval is connected;
exiting" under category `fastlane-helper`, a second after the last connection
closes & at least 11 seconds after it started.

## WIN, PREF, CTL, DIAG

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `WIN-001` | Fullscreen entered (`entrance=` gives the opening dim and fill in ms) and exited, an entrance cancelled, frame re-pinned after a display change, windowed frame moved or rejected, a Dock that stayed on screen asked to hide again; ordering and Mission Control lines with profiling | `StreamFullscreenMode`, `StreamInputController.exposeDidChange` | session |
| `WIN-002` | The stream window takes the stream's shape ("taking its shape", "taking a new shape" after a display change, or "kept the picture's shape after a display change") | `WindowConfigurator.configureWindow` | session |
| `PREF-001` | Key bindings could not be saved | `InputPreferences` | app |
| `CTL-001` | A `serval://` command and its tagged reply | `ControlURL.handle`, `.reply` | app |
| `DIAG-011` | A session log could not be created; its lines go to `serval.log` | `StreamDiagnostics.init` | app |

`WIN-001` "re-pinned" lines appear when a display is attached or removed
under fullscreen; many with the same `to` means something is fighting the
frame. `WIN-002` logs once per shape change; the window moving outside that
line is a defect. A resize within 10 s of a display arrangement change is
undone, because macOS restores per-arrangement frames. The `CTL-001` reply is
`<tag> <ok|error> <text>`; `serval-ctl.sh` matches `" <tag> "`.

## Retired codes

Codes aren't reused, so old logs stay readable.

| Code | Was | Why |
|---|---|---|
| `HOST-030` | The host wouldn't serve its app list | Protocol 2 has no app list. |
| `HOST-080` | Quitting the host's running app failed | Protocol 2 has one desktop session. |
| `AUD-009` | Echo cancellation could not be enabled | Voice processing was removed: its unit can't split capture and playback across devices, which a microphone picker needs. |
| `HDR-R02` | The EDR re-assert loop | Removed. |
| `HDR-R03` | Screen parameters settled | Nothing read it. `HDR-R01` records the display's headroom for each stream. |
| `HDR-L01` | A decoded-luma reading, 30 a second | It looked for brightness pulses that were fixed, & filled most of a profiled log. |
| `DIAG-010` | The per-second detail file could not be created | The tape moved into the session log. |

## Source

`Core/Sources/MoonlightCore/Diagnostics/ServalLog.swift` defines the codes,
their scope and the `ServalLog` facade. `DiagnosticsLog.swift` is the writer
(off-thread, collapses repeats). `Core/Sources/CServalLog/ServalLog.c` is the
core's log bridge and filter. `Serval/ServalLogLaunch.swift` is the launch
hook and `Serval/StreamDiagnostics.swift` the per-session file.

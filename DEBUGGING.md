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
- Every core line (`CORE-002`), including connection stages, ports and the
  per-frame loss-recovery lines. Off, those are dropped and `NET-011` sums up
  each burst of loss.
- `HDR-T01`, `HDR-L01`, `HDR-R03`, `CUR-010`, `AUD-012`, `AUD-013`, `SES-006`,
  `INP-001`, and the `WIN-001` ordering and Mission Control lines.
- Core Video timing (`cv*` tape fields, V-Sync on only): `cvPer` refresh
  interval, `cvLead` time from callback to predicted output, `cvWait` and
  `cvWaitW` mean and worst time a frame waited in the presenter, `cvLate`
  mean time past the target, `cvMiss` frames enqueued late. A `cvWait` near
  half of `cvPer` is normal; rising `cvMiss` with `cvLate` means missed
  refreshes.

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
| `APP-001` | Launched, with version and build | `ServalLog.onLaunch` | app |

## SES, one stream attempt

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `SES-004` | The attempt began: size, rate, bitrate, scope, `display=<name> (<window\|pinned\|fallback>)`, resume, key source | `StreamController.openSessionLog` | session |
| `SES-001` | Streaming, with ms since the launch request | `StreamController.startSamplingStatistics` | session |
| `SES-002` | Stopped here, with why; also a launch answered after Stop, whose session is closed | `StreamController.stop`, `.closeLateSession`, `.watchForSleep` | session |
| `SES-003` | Measurement summary (also copied into the session log) | `StreamController.logSessionSummary` | app |
| `SES-005` | The session reported an unsupported audio configuration | `StreamController.handle`, `.log` | session |
| `SES-006` | Stream window attached. Profiling only | `StreamController.attach(window:provider:)` | session |
| `SES-007` | Host request timing and decisions: Connect, teardown wait, serverinfo and the resume/launch choice, launch/resume answered, cancel answered/failed/not answered within 1.5 s, session closed after cancel, start interrupted by Stop | `AppModel.stream(on:)`, `.prepareLaunch`, `StreamController.begin`, `.start`, `.closeHostSession`, `.waitForHostToBecomeIdle` | session |
| `SES-020` | The host ended the stream, it stopped answering, or the connection failed at a stage | `StreamController.handle`, `.terminated` and `.stageFailed` | session |
| `SES-030` | The host still reports a session after cancel, or stopped answering while it closed | `StreamController.waitForHostToBecomeIdle`, `.start` | session |
| `SES-040` | The start failed, with ms since the request; or no address answered | `StreamController.start`, `.begin` | session |
| `SES-050` | `session-keys.json` could not be read or written | `SessionKeyStore` | app |
| `SES-060` | A Connect arrived while another was still connecting | `AppModel.stream(on:)` | app |
| `SES-070` | `session-summary.json` could not be read or written | `SessionSummaryStore` | app |

`session-keys.json` (beside `hosts.json`) holds each host's launch key so a
relaunch after a crash can rejoin the session; such a resume says "key
recovered from disk" in `SES-004`. `session-summary.json` is the latest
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
polling-rate problem; otherwise read `staleDrop`, `cli`, `decode` and `stallM`
in the tape.

## HDR and colour

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `HDR-R01` | The HDR-auto decision and its inputs, including `screen` and `screenSource` | `StreamDiagnostics.recordNegotiation` | app |
| `HDR-R03` | Screen parameters settled, with EDR (coalesced 250 ms). Profiling only | `AppDelegate.logScreenReading` | app |
| `HDR-T01` | Colour-path change inside a stream. Profiling only | `StreamController.logColorEvents` | session |
| `HDR-L01` | Decoded-luma reading. Profiling only | same | session |
| `HDR-P01` | The host pushed an HDR mode change | `VideoToolboxRenderer` | session |
| `HDR-M01` | HDR mastering metadata accepted (and after how many rejected reads) | `VideoToolboxRenderer` | session |
| `HDR-M02` | Metadata rejected for zero mastering luminance; once per run of rejections, retried each second | `VideoToolboxRenderer` | session |
| `HDR-C01` | Caracal Color sent the display profile | `StreamColorMirror.start` | session |
| `HDR-C02` | The host applied it: mechanism, slot, source, host display mode | `StreamColorMirror.finish` | session |
| `HDR-C03` | The host refused or failed, didn't answer, or the modes mismatch | `StreamColorMirror` | session |
| `HDR-C04` | Session ended; SDR tagging back to BT.709 | `StreamColorMirror.stop` | session |

A healthy stream logs `HDR-C01` then `HDR-C02` within a second or two.
`mechanism srgb` on an SDR stream switches decode tagging to piecewise sRGB.
`slot` is the Windows default-profile list written (`standard` for SDR,
`extended` for HDR); `source` is `icc` (profile copied) or `parametric`
(rebuilt, for LUT profiles). No `HDR-C01` means Caracal Color is off or the
stream never reached `SES-001`. `HDR-C03` with `409 (no_active_session)` means
the host's `caracal_color` key is off.

Windows keeps a system-wide profile list and one per user, and reads the
user's own for a display once they turn on "Use my settings for this device".
Caracal writes whichever one Windows reads and logs it on the host (`user list`
or `system list` in its `Caracal Color:` line). `HDR-C03` with `scope_unknown`
means Windows didn't say which list it reads; `list_unreachable` means the
host couldn't open the signed-in user's list.

`HDR-R01`'s `pqNormalised` false means an Apple panel, where nothing is sent;
true with `sdrWhiteNits` 0 means the feature is off or the stream is SDR.
`stream.hdrReferenceWhiteNits` (80 to 480, no UI) overrides the default 200
nits. One PC measured composited SDR white at 1.022x the pin, which an override
of 196 cancels:

```bash
defaults write com.rootbloader.serval stream.hdrReferenceWhiteNits -int 196
defaults delete com.rootbloader.serval stream.hdrReferenceWhiteNits
```

## HOST, discovery and reachability

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `HOST-010` | No address on record answered, or none stored | `AppModel` address resolution, `.absorb` | app |
| `HOST-011` | One address didn't answer over TLS, with the reason (on the way down only) | `AppModel.refresh` | app |
| `HOST-012` | No address answered over TLS; lists what was tried; also a launch probe that got no answer | `AppModel.refresh`, `.prepareLaunch` | app |
| `HOST-013` | An address refused an unpinned TLS connection too | `AppModel.refresh` | app |
| `HOST-014` | Answers TLS but the stored certificate no longer matches; re-pair | `AppModel.refresh` | app |
| `HOST-015` | Answers with a different Caracal protocol version | `AppModel.refresh` | app |
| `HOST-016` | This Mac's network path changed (old -> new interfaces); failing hosts are reprobed | `AppModel.noteClientPath` | app |
| `HOST-017` | A failing or unchecked host answered: address, scope, ms. Also the address a Connect settled on | `AppModel.refresh`, `.prepareLaunch` | app |
| `HOST-020` | macOS denied local network access | `AppModel` | app |
| `HOST-040` | Pairing failed | `AppModel.beginPairing` | app |
| `HOST-041` | Pairing succeeded | `AppModel.beginPairing` | app |
| `HOST-050` | A paired host no longer knows this Mac (usually a reinstall) | `AppModel.unpair` | app |
| `HOST-051` | Removing a host also took this Mac off the host's paired devices, or says why it couldn't | `AppModel.remove` | app |
| `HOST-060` | Unpaired stored hosts dropped | `HostStore` | app |
| `HOST-061` | A discovered host folded into a record at another address | `HostStore` | app |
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
| `INP-031` | The stream's display refreshes faster than the main display, so mouse events arrive at the slower rate | `StreamController.checkMouseInputGating` | session |
| `INP-032` | GameController stopped delivering mouse movement while macOS kept reporting it, so games use macOS mouse events; or it came back and games use it again | `StreamInputController.fellBackFromSilentGameController` | session |
| `INP-040` | A controller motor could not be prepared: locality, step, error | `PreparedHapticMotor.init` | session |
| `CUR-001` | A cursor-sync acquire went unacknowledged | `StreamInputController` | session |
| `CUR-010` | Cursor-sync trace. Profiling only | `StreamController.sampleStatistics` | session |

Two `INP-030` mice is normal (trackpad and mouse). `INP-031`'s fix is a macOS
display setting, named in its toast. A wired Xbox pad never rumbles and never
logs `INP-040`: macOS's USB driver drops rumble; over Bluetooth it works.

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
  "fskit_agent"'` shows the path it tried.

## CORE

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `CORE-001` | The core's log sink attached | `ServalCoreLog.install` | session |
| `CORE-002` | A line from moonlight-common-c | `ServalCoreLog.write` | session |

Written from the core's threads by enqueueing only. With profiling off,
`Core/Sources/CServalLog/ServalLog.c` drops stage `done` pairs (a failed stage
prints as one line, "Starting RTSP handshake... failed: 5"), port and buffer
lines, and loss-recovery lines before formatting them. First packets,
termination reasons, control-stream silence and every failure always pass.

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

## WIN, PREF, CTL, DIAG

| Code | Condition | Emitted by | Scope |
|---|---|---|---|
| `WIN-001` | Fullscreen entered (`entrance=` gives the opening dim and fill in ms) and exited, an entrance cancelled, frame re-pinned after a display change, windowed frame moved or rejected; ordering and Mission Control lines with profiling | `StreamFullscreenMode`, `StreamInputController.exposeDidChange` | session |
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
| `DIAG-010` | The per-second detail file could not be created | The tape moved into the session log. |

## Source

`Core/Sources/MoonlightCore/Diagnostics/ServalLog.swift` defines the codes,
their scope and the `ServalLog` facade. `DiagnosticsLog.swift` is the writer
(off-thread, collapses repeats). `Core/Sources/CServalLog/ServalLog.c` is the
core's log bridge and filter. `Serval/ServalLogLaunch.swift` is the launch
hook and `Serval/StreamDiagnostics.swift` the per-session file.

# App Intents and `serval://` commands

Serval has sixteen App Intents. Shortcuts and Spotlight see all of them; Start
Stream, Stop Stream, Wake Host and Get Diagnostics are also App Shortcuts that
need no setup. Scripts can't fire an app's App Intents, so each one that makes
sense from a shell is also a `serval://` command, and `Scripts/serval-ctl.sh`
sends a command and prints its reply.

Code: `Serval/Intents/` (`ServalIntents.swift` for streams and hosts,
`ServalSettingsIntents.swift`, `ServalStatusIntents.swift`,
`IntentSupport.swift`, `ServalHostEntity.swift`, `ServalShortcuts.swift`) and
`Serval/ControlURL.swift` for the URLs.

## Rules every intent follows

- **Cold launches wait for the host list.** `liveAppModel()` waits for startup,
  so "isn't on Serval's host list" always means the host isn't saved.
- **Validate, then write, then report what stuck.** Settings intents check the
  whole request before writing anything, refuse an empty call, and reply with
  values read back from the store.
- **One set of limits.** Resolution 1 to 8192 per side, 20 to 480 fps, 500 to
  500,000 kbps: `StreamLimits` in Core, used by the intents, Settings and the
  session.
- **Errors say what to do.** Everything throws `ServalIntentError` with
  readable text, and the URL replies use the same text.
- **`perform()` is `@MainActor`**, because the stores it touches are.

## Streams

| Intent | Parameters | Does |
|---|---|---|
| Start Stream | Host; Start in Fullscreen (optional) | Shows the connecting screen and returns without waiting for the connect. Fullscreen overrides Settings for this stream only. Opens the app. Refused while any stream is on screen, including an ended one. |
| Reconnect Stream | none | Presses Reconnect on an ended stream's card. Returns without waiting for the connect. |
| Stop Stream | Stop session on host (default on) | Ends the stream and returns once teardown has finished, so a following step reads this attempt's summary. Off leaves the host's session running, which is what an ended card's Done does. |
| Set Fullscreen | Fullscreen | Enters or leaves fullscreen. Refused with "still starting" or "has ended" when the stream can't. Opens the app. |
| Release Control | none | Releases pointer and keyboard, like ⌘U. |

## Clips

Both need Advanced profiling. One clip is kept, in `Clips/clip.servalclip`
beside the logs folder. It shows whatever was on screen, so don't attach it to
a report or commit it.

| Intent | Parameters | Does |
|---|---|---|
| Record Clip | Seconds (1 to 8, default 5) | Asks the host for a keyframe, then saves the running stream's encoded video over the last clip. Returns once it's written. |
| Play Clip | Start in Fullscreen (optional) | Plays the clip on a loop at its own frame rate through the real decoder & window. There's no host, network or audio. Stop Stream ends it. |

## Hosts

| Intent | Parameters | Does |
|---|---|---|
| Pair Host | Host | Starts pairing and opens the app to show the PIN. Doesn't wait for the PIN. |
| Remove Host | Host | Forgets the host and, in the background, takes this Mac off the host's paired devices (`HOST-051`). |
| Wake Host | Host | Sends Wake-on-LAN and says what happened: "Sent N wake packets", "already online", or an error (not paired, no MAC or address, send failed). |
| Get Host Status | Host; Refresh first (default on) | The sidebar's words plus session and pairing, e.g. "HOST-NAME: Ready · no desktop session · paired". Refresh asks the host first (waiting for a check already under way); off reads the row as it stands, including Checking. |

The Host parameter resolves from `hosts.json`, so Spotlight lists hosts while
Serval isn't running. Pairing and removal are intents only: a URL any local
process can open must not change the paired-host set.

## Settings

| Intent | Parameters | Does |
|---|---|---|
| Configure Stream | Width, Height, Follow display resolution, Frame rate, Follow display frame rate, Display, Open streams, HDR, Codec, 4:4:4 colour, Audio, Caracal Color, Caracal Chat, Remote bitrate on Wi-Fi, Show statistics, Advanced profiling, Hide in stream window (all optional) | Changes only what's given. Stream format applies to the next stream; Caracal Chat and Show statistics apply to a running stream too; Advanced profiling shows its HUD rows at once and its extra logging from the next attempt. Hide in stream window leaves out the hidden host list, title bar backing or pointer hints at once, needs Advanced profiling, & resets when Serval restarts. Width and height go together, and a fixed size or rate conflicts with following the display's in the same call. Display is a screen's picker name, or `window` for the display Serval's window is on (`main` still works); the reply prints `display=window`. |
| Set Bitrate | Network (On this network / Away from home / Both, default Both); Mode (automatic / preset / custom); Preset; Bitrate (kbps) | The same model as Settings' Network section. Automatic follows resolution and frame rate. |
| Configure Controls | Pointer, Two fingers, Caracal Cursor, Caracal Clipboard, Require modifier for Windows key (all optional) | Caracal Cursor also applies to a running stream; the rest from the next stream. |

## Diagnostics

| Intent | Parameters | Does |
|---|---|---|
| Get Diagnostics | Live stats / Full metrics / Latest attempt summary / Stream state / Element switches | Live stats is the one-line HUD readout, Full metrics every measurement group; both refuse while connecting or after the stream ended. Latest attempt summary reads `session-summary.json` (survives relaunch, covers failed connects). Stream state always answers: "none", or what the stream window shows (status, detail, ending code, actions, streamed, interrupted, fullscreen, captured, microphone, cursor handoff). Element switches prints `name=0\|1` for each part `element-cost.py` switches (`hostlist`, `titlebar`, `hints`, `stats`, `mic`), then `profiling` & `clip`, which is 1 when a clip is saved. |
| Get Extension Status | none | WiFi FastLane and Crate drive state, as the Extensions tab shows them. Read-only: System Settings owns the switches. |

## `serval://` commands

`open -g "serval://<command>?<key>=<value>&tag=<id>"` runs the command, and the
reply is one `CTL-001` line in `serval.log` tagged with the id. Use the
wrapper, which makes the tag, waits for the reply, prints it, and exits 0 on
ok, 1 on error, 3 on no reply within 10 s:

```bash
Scripts/serval-ctl.sh status host=HOST-NAME refresh=0
```

A key a command doesn't take is an error, so a typo can't pass as a no-op.
Boolean keys take `0` for false and anything else for true. `configure` takes
`width`, `height` and `fps` only as whole numbers; anything else is an error.
It also accepts `vsync` & ignores it: the setting is gone & every frame is
timed to a display refresh, but older scripts send the key. Multi-line replies
are joined with ` | `.

| Command | Keys | Intent |
|---|---|---|
| `start` | `host` (required), `fullscreen` | Start Stream |
| `reconnect` | none | Reconnect Stream |
| `stop` | `session` (default 1; 0 leaves the host session running) | Stop Stream |
| `fullscreen` | `on` (default 1) | Set Fullscreen |
| `release` | none | Release Control |
| `wake` | `host` | Wake Host |
| `status` | `host`, `refresh` (default 1) | Get Host Status |
| `configure` | `width height matchdisplay fps followfps display launchmode hdr codec yuv444 audio color mic remotewifi stats profiling hide=none\|hostlist,titlebar,hints` | Configure Stream |
| `bitrate` | `scope=local\|remote\|both` plus exactly one of `preset=quality\|balanced\|performance`, `kbps=<n>`, `auto=1` | Set Bitrate |
| `controls` | `pointer gestures cursor clipboard startmenu` | Configure Controls |
| `diagnostics` | `kind=live\|full\|summary\|stream\|elements` (default live) | Get Diagnostics |
| `extensions` | none | Get Extension Status |
| `record` | `seconds` (1 to 8, default 5) | Record Clip |
| `replay` | `fullscreen` | Play Clip |

## Adding an intent

1. Put it in the right file: streams and windows in `ServalIntents.swift`,
   settings in `ServalSettingsIntents.swift`, read-only status in
   `ServalStatusIntents.swift`.
2. Mark `perform()` `@MainActor`; get the model with `try await liveAppModel()`
   and hosts with `hostRecord(for:in:)`.
3. A picker over a Core enum needs a mirror `AppEnum` in the app target (the
   metadata processor can't read enums from another module); keep raw values
   identical, as `HDRModeChoice` does.
4. New failures get a `ServalIntentError` case with text a person can act on.
5. Settings intents: every field optional, an empty call throws
   `nothingToConfigure`, validate everything before the first write, reply
   with values read back.
6. Add the URL in `ControlURL.swift`: a command function, a `handle` case, its
   keys in `knownKeys`, and a line in `serval-ctl.sh`'s examples if useful.
   Replies are one log line.
7. Testable logic goes in `Core/` (the app target has no test bundle).

# Serval

Serval is a macOS game-streaming client. It streams the desktop of a Windows PC running [Caracal](https://github.com/RootBloader/Caracal), its host, and works only with that host: Serval looks for `_caracal._tcp` on the network and rejects any host whose `/serverinfo` doesn't report the Caracal protocol version it speaks. A stock Sunshine host won't show up or pass a manual add.

Serval needs macOS 27 or later on an Apple silicon Mac. Caracal needs 64-bit Windows 10 or 11.

## Screenshots

<table>
  <tr>
    <td align="center" colspan="6"><a href="screenshots/cursor.gif"><img src="screenshots/cursor.gif" alt="The pointer crossing between a Windows stream and the Mac desktop"></a><br><b>Caracal Cursor</b></td>
  </tr>
  <tr>
    <td align="center" colspan="6"><a href="screenshots/clipboard.gif"><img src="screenshots/clipboard.gif" alt="Text pasted from the Mac into Notepad, then a folder pasted from Windows into Finder"></a><br><b>Caracal Clipboard + Crate</b></td>
  </tr>
  <tr>
    <td align="center" colspan="3" width="50%"><a href="screenshots/host.png"><img src="screenshots/host.png" alt="Host page with Quick settings"></a><br><b>Host</b></td>
    <td align="center" colspan="3" width="50%"><a href="screenshots/stream.png"><img src="screenshots/stream.png" alt="Stream settings"></a><br><b>Stream</b></td>
  </tr>
  <tr>
    <td align="center" colspan="2" width="33%"><a href="screenshots/controls.png"><img src="screenshots/controls.png" alt="Controls settings"></a><br><b>Controls</b></td>
    <td align="center" colspan="2" width="33%"><a href="screenshots/editing-shortcuts.png"><img src="screenshots/editing-shortcuts.png" alt="Editing Shortcuts settings"></a><br><b>Editing Shortcuts</b></td>
    <td align="center" colspan="2" width="33%"><a href="screenshots/extensions.png"><img src="screenshots/extensions.png" alt="Extensions settings"></a><br><b>Extensions</b></td>
  </tr>
</table>

## Getting started

1. Install Caracal on the PC. [Its README](https://github.com/RootBloader/Caracal#installing) covers the installer and the optional drivers for controllers and audio.
2. On the Mac, unzip the release from the [Releases page](https://github.com/RootBloader/Serval/releases), move Serval to Applications and open it.
3. Allow local network access when macOS asks. Without it Serval can't reach the PC.
4. Select the PC in the sidebar and click **Pair**. Serval shows a four-digit PIN. On the PC, choose **Pair a Device** from Caracal's tray icon and type it in.
5. Click **Connect**.

If the PC isn't listed, it may be on another subnet or behind a router that drops Bonjour. Add it by address instead.

Two extras are off until you turn them on, under Settings > Extensions: the [Crate drive](#caracal-crate), which pastes files from the PC into Finder, and [WiFi FastLane](#wifi-fastlane).

## Streaming

- **Resolution.** The menu has 36 sizes, from 1024x768 to 7680x4320. By default the stream follows the real resolution and refresh rate of the display Serval's window is on (Settings calls it Window's display), not the scaled Retina framebuffer. Reconnect after docking or undocking picks up the new display.
- **Frame rate.** The slider runs from 30 to 240 fps; the field beside it takes 20 to 480.
- **Bitrate.** 500 to 500,000 kbps, set separately for your home network and away from home. A new install starts at 325 Mbps at home and 15 Mbps away. Auto follows the resolution and frame rate, and stops at 30 Mbps away from home.
- **4:4:4 chroma.** On by default, because a desktop is mostly text and 4:2:0 smears coloured text. H.264, HEVC and AV1 all have 4:4:4 profiles. With 10-bit 4:4:4 available, HDR and 4:4:4 share a stream; where only 8-bit exists, 4:4:4 wins.
- **HDR and codec.** HDR can be automatic, always on or off. The codec is automatic unless you pick H.264, HEVC or AV1.

Caracal builds a virtual display for each stream. That's why a stream can run at a size and refresh rate the PC's monitor doesn't have, or on a PC with no monitor.

VideoToolbox decodes the video. Serval gives the display one frame per refresh: each frame carries the time of the refresh it's for, & one that would share a refresh with the frame before it waits for the next. Audio is Opus in stereo, 5.1 or 7.1, decoded with NEON code chosen at compile time.

## Window and shortcuts

One window holds the host browser and the stream. Paired hosts are saved. Hosts that Bonjour finds but you haven't paired aren't, so other people's PCs don't collect in the list.

A stream opens in a window that takes up to two thirds of the screen, or fullscreen with the Dock and menu bar hidden. While it runs, Command-Q and Command-W must be held for 1.5 seconds, since games use nearby keys. Command-U releases the pointer and keyboard.

When a stream struggles, a message names the cause: the Mac, the host's encoder (over 15 ms a frame), the network, or mouse motion arriving in batches.

## Caracal Cursor

The pointer changes hands at the edge of the video. Leave the video and the Mac cursor appears where the Windows one was; come back and the Windows cursor starts where your hand is. A fullscreen game that hides or confines its cursor turns handoff off, so the pointer can't leave mid-game. The switch is in Settings > Controls.

Both sides use the rendered video rectangle as the coordinate space. Serval sends the pointer as a normalized point on a 0 to 65535 scale. Caracal maps it through the same capture rectangle it uses for `GetCursorPos`, which keeps rounding error under one Windows pixel whatever the Retina scale, letterboxing, stream resolution or Windows scaling. Each ownership change carries a generation number, so a late message from the previous owner is ignored.

| Windows cursor | Mac source | Sent as |
| --- | --- | --- |
| Visible desktop cursor | AppKit delta | Change to the normalized position |
| Hidden, clipped or fullscreen game | `GCMouse`, or AppKit when unavailable | Relative motion |
| Absolute mode | AppKit position | Normalized absolute position |

## Caracal Clipboard

Text, images, RTF and HTML copied on one computer paste on the other during a stream, and what already crossed stays after the stream ends. Command-C, Command-V and Command-X reach Windows as Control chords, and releasing Command doesn't open the Start menu. A paste made right after a copy on the Mac waits for the copy to land. Apple's Universal Clipboard works through it, so something copied on an iPhone pastes on the PC.

## Caracal Crate

Copy files or folders on either computer and paste on the other. The bytes move when you paste, so each side shows real progress in its own copy window: Explorer on Windows, Finder on the Mac. The receiver fetches up to four ranges at a time over the paired TLS connection. Crate needs Caracal Clipboard turned on.

Files copied on Windows reach the Mac through the Crate drive, an FSKit volume that Finder's sidebar doesn't list and that stores nothing on disk. Turn on Serval Crate once in System Settings, under General > Login Items & Extensions > File System Extensions.

Transfers are held to 150 Mbps in each direction so they leave room for the video. Change that, or remove the limit, in Settings > Extensions.

## Caracal Chat

Chat sends the Mac's microphone to Windows, where games and Discord see it as the Steam Streaming Microphone. The PC needs that driver; [Caracal's README](https://github.com/RootBloader/Caracal#optional-drivers) explains how to install it.

It's off until you turn it on, from Quick settings on the host's page or with Command-Shift-M. Choose the microphone in Settings > Stream. Serval resamples it to 48 kHz mono and sends 20 ms Opus frames on the stream's audio socket. There's no echo cancellation, so use headphones. Xbox 360 Mode, in the same settings, makes your voice sound like an Xbox 360 headset.

## Caracal Color

Caracal Color changes two Windows settings, & only for an HDR stream.

The first is the SDR content brightness, set so white in Windows matches white on the Mac. On an external display that's 203 nits, which macOS shows at white at every brightness. A built-in display shows 203 nits at white only while its own white is at or under 203 nits, so it gets the larger of 203 & its own white when the stream starts, up to 480 nits. The level is set once, so it doesn't follow a brightness change during the stream, & the host puts it back when the stream ends.

The second is the peak brightness Windows reports for the display, so HDR content fits under it. It's the panel's own figure where the display states one, & the display's HDR headroom times 203 otherwise.

The picture goes through the same macOS video layer with Caracal Color on or off, so macOS scales it as the Mac's brightness changes, the way it does for its own HDR video. [DEBUGGING.md](DEBUGGING.md#hdr-and-colour) has a command that changes the white level.

### Testers wanted: Apple XDR displays

The white level & the peak were checked on a third-party HDR10 monitor & on a 500-nit built-in display. Neither has been checked on a MacBook Pro's Liquid Retina XDR display or on one of Apple's external XDR displays.

If you have one, start an HDR stream with Caracal Color on. Then open Settings > Stream, click **Open Logs Folder** under Diagnostics, & find the `HDR-P02` & `HDR-P03` lines in the newest `session-<number>.log`. Open an issue with those two lines, the display model, & whether white in Windows matches white in Finder at low, middle & full brightness.

## Pairing and host settings

Jumpstart pairs without a PIN or a monitor on the PC. Serval writes a signed file, `jumpstart.txt`, to a USB drive, and Caracal pairs when you plug the drive into the PC. The file expires after 120 minutes and works once.

Caracal's settings can be changed from the Mac under Settings > Host setup. The host serves the list, 95 settings and one command, so the Mac shows what that version of Caracal has. Six of them can lock you out and ask for confirmation. The four that change the host's address or identity also make you type the new value again.

## WiFi FastLane

AirDrop's channel hopping causes latency spikes on Wi-Fi. WiFi FastLane is an optional root helper that takes the `awdl0` interface down during a Wi-Fi stream and brings it back afterwards. AirDrop, AirPlay, Sidecar and Continuity pause in between. Click Install in Settings > Extensions, then approve it in System Settings.

## Automation and logs

Shortcuts can start and stop streams, change settings and read diagnostics through App Intents. Scripts can do most of the same through `serval://` URLs. [INTENTS.md](INTENTS.md) lists both.

For the logs, open Settings > Stream and click **Open Logs Folder** under Diagnostics. [DEBUGGING.md](DEBUGGING.md) explains every line.

## Network

| Port | Carries |
| --- | --- |
| TCP 9411 | TLS API, pairing, clipboard and files |
| TCP 9412 | RTSP |
| UDP 9413 | Input |
| UDP 9414 | Video |
| UDP 9415 | Audio |

Input has its own socket, so video traffic can't queue it. Discovery uses Bonjour, `_caracal._tcp`. To stream from outside your home network, all five ports must reach the PC.

## Building

Serval needs Xcode 27 or newer.

```bash
git clone --recursive https://github.com/RootBloader/Serval.git
cd Serval
open Serval.xcodeproj
```

Select the Serval scheme and choose Product > Build. Xcode leaves the app in its build products folder; building doesn't install or notarize it. `Scripts/test-core.sh` runs the Core tests.

Signing is automatic. The project is set to its own team, so to build it yourself choose your team for each of the three targets and replace `com.rootbloader.serval` with your own identifier everywhere in the project, including the name of the WiFi Fastlane plist. The app needs the FSKit Mounter capability and the extension needs FSKit Module. The app group follows from the team and identifier, so there's nothing to register for it. Sign in under Xcode > Settings > Accounts, and Xcode creates the certificate and profiles. Keep signing material outside the repository.

Debug and Release builds both use Apple Development. To share a copy, choose Product > Archive, then Distribute App > Direct Distribution. Xcode signs it with Developer ID and has Apple notarize it.

Caracal builds on Windows, and [its README](https://github.com/RootBloader/Caracal#building) has the steps.

Pull requests are welcome. Run the tests first and say what you tested.

## Releasing

GitHub doesn't run the tests or build the app, so do both before pushing.

1. Run `Scripts/test-core.sh`. Don't release if a test fails.
2. In Xcode, select the Serval project (not a target) and open Build Settings. Raise Marketing Version and add one to Current Project Version. The General tab changes only one target.
3. In `CHANGELOG.md`, change `[Unreleased]` to `[x.y.z] - YYYY-MM-DD` and add an empty `[Unreleased]` above it. Commit both changes as `Release x.y.z`.
4. Archive that commit with Direct Distribution. Open the exported app, check a stream, and zip it as `Serval-x.y.z.zip`.
5. Push. The Release workflow sees the new version and drafts a GitHub release with that changelog section and the source. It stops if the version or changelog is wrong.
6. Attach the zip to the draft and publish it.

To change something before publishing, delete the draft, push the fix, then run the Release workflow by hand from the Actions tab.

## Where the code came from

Serval isn't a Moonlight fork. It uses `moonlight-common-c` for the protocol, and the rest is Swift: VideoToolbox for decoding, Apple's crypto for pairing, SwiftUI for the app. Caracal is a fork of [LizardByte/Sunshine](https://github.com/LizardByte/Sunshine), with a display stack from [Nonary/vibeshine](https://github.com/Nonary/vibeshine).

## License

© 2026 Thomas Finnell. Serval is available under the [GPL-3.0](LICENSE) because it links `moonlight-common-c`. [NOTICE](NOTICE) lists the third-party code. The names Serval and Caracal identify these releases; a fork should use its own.

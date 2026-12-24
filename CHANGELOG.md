# Changelog

What changes in each version of Serval, newest first.

## [Unreleased]

## [1.10.11] - 2026-12-24

- Serval copes better with frames that arrive together after a short pause. It used to drop the fourth one & ask the host for a whole new picture, 14 times in 1.7 minutes of 240 fps test streams. With this change it didn't once.

## [1.10.10] - 2026-12-24

- A controller no longer stops responding after the input queue fills. Its sticks and triggers could stay stuck until the next button press.
- Caracal Chat sends a voice packet about every 20 ms. It used to send five at once every 100 ms.
- The microphone no longer cuts out about 0.2 seconds after some streams start. It was restarting itself.
- Long fullscreen streams stay smooth on a fanless Mac. The host list kept drawing behind the video. After three minutes at 240 Hz, an M2 got hot enough to miss up to 86% of refreshes. With the list hidden, it was still cool after ten.
- A stereo microphone chosen in Serval no longer loses its second channel when the Mac's default input is mono.
- SDR streams always decode with the sRGB curve Windows draws with. With Caracal Color off, mid-grey showed about 12% too dark.
- The statistics overlay costs the stream fewer frames. It redrew eight times a second, & about 3% of a 240 Hz display's refreshes repeated a picture. Now it redraws once a second, for 0.4%. Client shows that second's average & still turns orange when one frame took over 16 ms.
- Caracal Color no longer sends the Mac display's colour profile to Windows. It made colour-managed apps shift their colours: on a P3 display, pure red in Edge arrived as EA3323.
- With Caracal Color on, HDR streams show at the brightness Windows drew them. macOS applied its video tone curve, which on one display made a 100-nit grey 24% too bright and dimmed a 1000-nit highlight by 28%.
- With Caracal Color on, Serval tells the host how bright this display can get at its current brightness setting. Apps that follow the display's peak, such as Edge, fit their highlights under it. A game with a fixed peak of its own can still go over, and that part is cut off.
- Caracal Color works on Apple displays. It used to leave the Windows SDR brightness alone there.
- V-Sync is on by default. If it was ever switched on or off by hand, that choice stays.
- V-Sync loses fewer frames. Two could land in one display refresh, so the first was never shown & the next refresh repeated a picture. Over ten test streams on a 240 Hz display, the worst one missed 1.9% of refreshes. It was 23.7% before.

## [1.10.9] - 2026-12-22

Serval streams a Windows PC's desktop and games to an Apple silicon Mac. It needs macOS 27 or later, and [Caracal](https://github.com/RootBloader/Caracal) on the PC.

- **Streaming.** H.264, HEVC and AV1 at up to 7680x4320, with HDR and 4:4:4 colour. The stream follows the display's own resolution and refresh rate, in a window or fullscreen.
- **Hosts.** Finds Caracal hosts over Bonjour, wakes sleeping ones, and pairs with a PIN or a USB drive. Host settings and paired devices can be managed from the Mac.
- **Caracal Cursor.** The pointer moves between the Mac and the PC at the edge of the video.
- **Caracal Clipboard.** Text, images, RTF and HTML copied on one computer paste on the other.
- **Caracal Crate.** Files and folders copied on one computer paste on the other.
- **Caracal Chat.** Sends the Mac's microphone to the PC.
- **Caracal Color.** Applies the Mac display's colour profile to the stream.
- **WiFi FastLane.** An optional helper that pauses AirDrop's use of Wi-Fi during a stream.
- **Diagnostics.** A stats overlay, log files, and messages that say whether the Mac, the PC or the network is slowing a stream.
- **Automation.** Shortcuts actions and `serval://` commands.

# Changelog

What changes in each version of Serval, newest first.

## [Unreleased]

- A controller no longer stops responding after the input queue fills. Its sticks and triggers could stay stuck until the next button press.
- Caracal Chat sends a voice packet about every 20 ms. It used to send five at once every 100 ms.
- The microphone no longer cuts out about 0.2 seconds after some streams start. It was restarting itself.
- A stereo microphone chosen in Serval no longer loses its second channel when the Mac's default input is mono.
- SDR streams always decode with the sRGB curve Windows draws with. With Caracal Color off, mid-grey showed about 12% too dark.
- Caracal Color no longer sends the Mac display's colour profile to Windows. It made colour-managed apps shift their colours: on a P3 display, pure red in Edge arrived as EA3323.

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

# Changelog

What changes in each version of Serval, newest first.

## [Unreleased]

## [1.13.3] - 2026-12-30

- The Crate drive unmounts when Serval quits, crashes or is force quit. It stayed mounted & empty, because macOS refuses to let a sandboxed app unmount a drive like this one. The drive now shuts itself down when it loses its connection to Serval. One left by an older version goes at the next restart.
- The WiFi FastLane helper exits within seconds of Serval closing, & macOS starts it again for the next launch. It used to run until the Mac restarted, even after Serval was replaced or deleted. Restart once after this update to end the old one.
- Settings > Extensions says when macOS is using the Crate drive from another copy of Serval, & where that copy is. An old copy could stop the drive from mounting, & Settings still said it was ready.
- The Code link is gone from the host's page. It opened Settings > Licenses, which still has the source code & licenses for Serval & Caracal.

## [1.13.2] - 2026-12-30

- A click made while the mouse is moving fast lands where the button went down. Movement from after the press could be added to the movement before it, which put the pointer past the target by the time the click arrived.
- Fast mouse movement can't hold up keys & clicks. Serval kept sending new movement for as long as it came in, & everything queued behind it waited.
- Lost packets do less damage to the picture. After a large frame lost one of its parts, the loss of the next frame wasn't reported to Caracal, & a keyframe that arrived incomplete could be taken as received. Both now get a replacement frame.
- A packet rebuilt by error correction keeps the size Caracal sent. With a smaller packet size set on the host, the rebuilt ones added zeros to the middle of the frame & corrupted it.
- Sound waits longer for a late packet on a network that delivers them out of order: 30 ms, up from about 10. Skipping one early leaves a gap.
- Another device on the network can't end a stream with a forged disconnect message. Serval acted on any 12-byte one, whoever sent it. It now has to come from the PC's address & carry the stream's own IDs. A connection setup or control message that's recorded & sent again is refused too.
- The protocol code is up to date with moonlight-common-c of 2026-12-27. That also limits a broken video frame to 32 MB of memory, where a run of bad packets could use any amount, & fixes races between threads when a stream starts, loses packets or ends.
- Dragging the sidebar wider or narrower resizes the host list & the page with it. Both kept their old widths, so a wider sidebar had a gap beside the list & pushed the page past the window's right edge, until the window itself was resized.
- The Pair & End Stream button changes width smoothly. It jumped from 85 to 128 points in one frame while its words & icon were still fading. All three now move together over 0.3 seconds, & the old word is gone before the new one shows.
- The window doesn't wait for the graphics chip while a stream opens. The connecting picture was drawn on the thread that moves the window, & that thread stopped whenever the GPU was busy, for up to 119 of the resize's 360 ms. It's why some opens hung & others didn't. The picture now has a thread of its own. Setting it up moved there too, which took about 17 ms at every Connect.
- The stream's encryption key stays out of the logs. When a PC didn't answer a request to start or resume a stream, Serval logged the whole request address, & that address holds the key. It went to `serval.log` & the Mac's system log.
- A PC can't fill this Mac's memory with one reply. Serval used to hold whatever arrived. It now stops at 256 KB for most requests, 1 MB for host settings, the size asked for on a file range or a copied image, & 256 MB for the file list of a copied folder.
- Serval doesn't follow redirects from a PC. Caracal never sends one, & following it could've repeated an upload to another address.
- Reconnecting to a running session uses a new encryption key. Serval sent the old key again while the message counters restarted at 0, so keystrokes & other control messages from both connections were encrypted with the same key & counter values. Anyone who recorded both could work out parts of what was sent.
- Session keys aren't saved to disk any more. Serval kept each PC's key in `session-keys.json` so it could rejoin a session after a crash. It now keeps only which PCs have one open, & deletes the old file.

## [1.13.1] - 2026-12-29

- More failures use pink-red, the error color. A dropped stream or a failed connect had a plain white icon, a host list that wouldn't load had a gray one, & failed pairing, Add Host, Jumpstart, paste & host settings errors used the coral meant for warnings.
- Turning Caracal Chat on or muting it shows a blue icon. It was coral, as if something had gone wrong.
- The message on a stopped stream is shown in full. It was cut off after two lines, which hid the end of the sentence about reconnecting.
- The bar under Hold ⌘W & Hold ⌘Q can't get stuck at full. Its countdown could be dropped before the bar was on screen, which left it full for the whole 1.5 seconds. It now starts once the bar is in the window, & picks up at the right place if it's interrupted.

## [1.13.0] - 2026-12-29

- Hosts show up as soon as they answer. Serval waited 5 seconds before listing a PC that has both IPv4 & IPv6, & one PC that was asleep or had no IPv6 address kept every other PC off the list for as long as it was there. Each PC is now listed by itself, usually in under a second.
- The host list follows the network while it's open. A PC that shuts down, goes to sleep or changes its name or address is updated without reopening the window, & one that announces itself before Caracal has finished starting is listed when it's ready.
- A host's addresses follow what the PC has now. Turning IPv6 off on the router left the old IPv6 address on the host's page for good, & a new address from the router was filed beside the old one instead of replacing it.
- A PC that takes over an offline host's old IP address no longer unpairs that host. Serval read the other PC's answer as the host reinstalled. The answer is now ignored, & the new PC can be added at that address.
- One lost reply doesn't take a host offline. It takes two in a row, about 1 second apart.
- A short Wi-Fi drop leaves the host list alone. Hosts keep their rows & status for up to 10 seconds while this Mac has no network, & for 5 seconds after it wakes. They used to read as offline, or leave the list, on the first failed check.
- Rows slide & fade as PCs come & go, & a host's status fades to the new one. Both used to jump. Reduce Motion turns this off.
- Opening Serval goes straight to the host's page. The Checking card waits half a second, so a PC that answers in under 0.1 seconds doesn't flash a spinner first.
- A host that was reached from outside or over IPv6 goes back to its local address within 30 seconds of being on the same network again. It stayed on the slower route, at the lower bitrate for streaming away from home, until it next went offline.
- Discovery recovers by itself when macOS restarts its Bonjour service or Local Network access is turned on. With that access off, an empty list says so & links to the setting, instead of "Looking for hosts" forever.
- A PC under Not answering can be selected to see what to check, & hidden from its right-click menu until it answers. The explanation was cut off in the sidebar.
- The selected host's status dot no longer sits on a dark disc, & the green for a ready host matches the green button on a macOS window.
- The app icon is a solid gold serval with a full face, in place of the thin line drawing. The lines ran together at small Dock & Finder sizes.

## [1.12.0] - 2026-12-29

- Serval has a new look, Serval Black: graphite with gold. The app icon is a closer crop of the cat, drawn in gold. Buttons, switches & selections are gold instead of orange. The selected host keeps its status color, on a small dark disc.
- Warnings no longer look like ordinary controls. They were orange beside an orange accent, & are now coral. Errors are pink-red, & progress is blue.
- The connecting picture is redrawn as three layers of soft, coat-like spots. They turn slowly in opposite directions while long waves pass through them, at one steady speed. Each connection step speeds the whole picture up for about a second, & steps that arrive together don't add up. The spots are laid out differently for every stream. Reduce Motion still holds the picture still.
- The window moves more evenly as a stream opens & closes. Ending a stream no longer swaps the host page for a Checking card & back while the window shrinks, & the page is no longer laid out again on every step of the resize. On a fanless Apple silicon laptop with a 240 Hz display, the longest stall in a close went from about 24 ms to 17, & each step of an open takes 40% less main-thread time.
- Advanced profiling is one switch again. The three that left out parts of the stream window are gone from Settings & Shortcuts, & so is `hide=` in `serval://configure`. Clips are recorded & played from Shortcuts or a script. Settings shows Delete Clip whenever a clip is saved, even with Advanced profiling off.

## [1.11.1] - 2026-12-28

- The Dock hides again when a fullscreen stream is chosen in Mission Control. With one display, macOS could leave it drawn over the picture while reporting it hidden. Serval now checks whether the Dock is really gone, & asks again if it isn't.

## [1.11.0] - 2026-12-24

- A 240 fps stream shows more of its frames. Serval marked every frame show-immediately, & one handed over as macOS picked a frame for the next refresh was replaced before it was shown: a gameplay clip showed 170 to 234 of its 240 frames a second while Serval counted 240. Each frame now carries the time of the refresh it's for, & the same clip shows 239.3 to 239.9. On a bare video layer a frame also reached the display one refresh sooner, 4.2 ms at 240 Hz.
- A stream uses less graphics power. Every stream now goes through one macOS video layer: two extra layers for HDR are gone, & so is a hidden blur that kept the graphics chip at its top clock. On a fanless Apple silicon laptop playing a 3440 by 1440 gameplay clip at 240 fps, graphics power was 3.87 W before, 0.54 W with only the blur removed, & 0.01 W now.
- Caracal Color changes two Windows settings, only for an HDR stream, & nothing about how the Mac draws the picture. The Windows SDR brightness is set when the stream starts: 203 nits on an external display, & a built-in display's own white at that moment, from 203 to 480 nits. Windows is also told the panel's own peak where the display states one (993 nits from one monitor's own report, 465 in its 400-nit mode), & the display's HDR headroom times 203 otherwise. With it on, HDR brightness follows macOS's video tone curve again, as it does with it off.
- Mouse events are no longer held for the main display's refresh. They arrived once per refresh, 16.7 ms apart on a 60 Hz main display, whatever the mouse's own rate. Setting the `input.unsyncedEvents` default to false turns the change off.
- The pointer in a game keeps one speed while the Mac is busy. Serval reads a game's mouse through GameController & falls back to macOS mouse events when that goes silent. With the main thread behind, a hand that had stopped looked like a silent mouse, & the queued movement was sent a second time. The check now goes by when each movement happened, both sources send the same distance, & `INP-032` in the session log records every switch with its reason.
- Leaving a game for the Windows desktop no longer changes the pointer's speed in the middle of a movement. With Caracal Cursor on, the switch to desktop motion waits for the hand to pause.
- The V-Sync setting is gone from Settings & Shortcuts, because every frame is now timed to a display refresh. `serval://configure` still accepts `vsync=` & ignores it, so older scripts don't fail.
- The pointer lines up with the picture when a stream is letterboxed. Its position was mapped over the whole stream window, black bars included, so the Windows cursor sat away from the Mac's.
- A game cursor resting against an edge of the Windows desktop keeps its movement along that edge. A mouse report that also leaned outward was dropped whole while Serval decided whether the pointer was leaving the stream.
- Absolute pointer mode places the cursor more finely than one Mac point. It sent whole points, so a window with fewer points than the Windows desktop has pixels couldn't reach every pixel.
- The pointer no longer jumps on the first small nudge after Serval parks the hidden cursor close by. A short parking move was subtracted from the next movement whether or not that movement contained it.
- A mouse wheel that turns several notches inside one report sends that many clicks. It sent one.
- The statistics overlay redraws only the numbers that changed. A redraw costs a fullscreen stream about 2 frames at 240 Hz, & an overlay whose numbers hold still costs none.
- Advanced profiling can record five seconds of a stream & play it back without a PC, & can leave out parts of the stream window to measure what each one costs. It also reads the display less often during a stream.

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

# screencap

Minimal macOS app (Objective-C, no Xcode project) that shows the screen of a
USB-connected iPhone/iPad, plays its audio through the Mac, and logs every layer
of the connection so screen-capture problems can be diagnosed. See `SPEC.md`
for the requirements.

## Build & run

Requires the Xcode Command Line Tools only (macOS 14+).

```sh
make                      # -> build/screencap.app (ad-hoc signed), build/screencap.dSYM
make run                  # open the app
make selftest             # headless checks, exit 0 = pass
build/screencap.app/Contents/MacOS/screencap --log-level debug   # run from a terminal, logs on stderr too
```

### Camera / microphone permission (TCC)

- The app is ad-hoc signed with the designated requirement `identifier "local.screencap"`,
  so a rebuild keeps the same identity and macOS does not ask again after every `make`.
- macOS attributes the permission to the *responsible* app. Started with `make run` /
  `open build/screencap.app`, that is **screencap** itself (listed as "screencap" in System
  Settings › Privacy & Security › Camera / Microphone). Started by running the binary from a
  terminal, it is the **terminal app** (Terminal, iTerm, …): the prompt names the terminal and
  the grant (or denial) applies to everything that terminal runs. To see stderr while keeping
  the permission on screencap, use `open build/screencap.app --args --log-level debug` and
  `tail -f` the newest file in `~/Library/Logs/screencap/` (same lines as stderr).
- Until camera access is granted no capture session is opened (device/USB/system-log watching
  runs from launch). If it is denied the status bar says so and the app does not retry.

### Flags

| Flag | Meaning |
|---|---|
| `--selftest` | Headless: CMIO opt-in, read the CMIO device list, list capture devices with CMIO plug-in IDs (every device still present must map to a plug-in; a device that vanishes mid-check is a device event and is not counted), start IOKit USB watching and check it finds the same Apple USB devices as an independent registry walk (rechecked up to 3 times 1 s apart if an iPhone re-enumerates in between), verify the level-meter math on synthetic audio, start `log stream` and wait up to 2 s for its first line, then emit an `os_log` marker in a `com.apple.cmio*` subsystem and require it to come back parsed within 5 s, verify the log file is still on disk with this run's banner. Exit 0 iff every non-device step passed (an attached iPhone is informational only); works at every `--log-level`. |
| `--log-level debug\|info\|warn\|error` | Minimum level for log lines (default `info`). `debug` also runs `log stream --level debug` and logs per-frame drops, synchronizer rate changes, etc. |

### Logs

Every line goes to three sinks with the same text: the log panel (last ~5000
lines; lines over 2000 characters are shortened there only), stderr, and
`~/Library/Logs/screencap/screencap-<UTC timestamp>.log` (one file per launch, e.g.
`screencap-20261203-084433-649Z.log`, with a `-1`, `-2`… suffix if two instances start in the
same millisecond). The newest 10 are kept; a file that another running instance still has
open (it holds an `flock`) is never deleted, so more than 10 can exist while many instances run.
The first two lines (`[app] screencap … pid …` and `[app] log file: …`) are written at every
`--log-level`.

stderr never blocks the app: if nothing reads it (paused pager, Ctrl-S) lines beyond a 256 KB
backlog are dropped from stderr only (a `[screencap: N line(s) dropped …]` note follows when it
drains); if the reader goes away (`screencap 2>&1 | head`) stderr is dropped as a sink and the
app carries on (`[app] stderr closed` in the file).

Format: `2026-12-03 03:22:38.356 INFO  [tag] message`

| Tag | Source |
|---|---|
| `[app]` | App lifecycle, CMIO opt-in result (the opt-in runs off the main thread; the window stays responsive while the iOS plug-in loads), TCC (camera/microphone) status, target-device selection, disconnect/reappear (with gap duration). |
| `[timeline]` | Milestones measured from the CMIO opt-in: opt-in → (USB arrival) → CMIO iOS device appeared → iOS AVCaptureDevice connected → capture session running → first video frame / first audio sample; logged again on every reattach (disconnect/reappear, wake). |
| `[cmio]` | CoreMediaIO / AVCaptureDevice detail: every device with its DAL plug-in bundle ID (`com.apple.cmio.DAL.iOSScreenCapture` = iOS), `isConnected`/`isSuspended`/`inUseByAnotherApp` (and their changes), formats, CMIO device list additions/removals, connect/disconnect notifications, and CMIO `DeviceIsRunningSomewhere` for the target before each attach (this, not `inUseByAnotherApp`, shows another app such as QuickTime holding the iPhone; it is read once this app's previous session has settled, and a 1 must repeat 250 ms later, so the app's own just-stopped session is not blamed on another process). It is not read during a stall: while this app's session runs it is always 1. Non-iOS cameras are logged here but hidden from the picker. |
| `[usb]` | IOKit notifications for Apple (0x05ac) USB devices: arrival/removal, product ID, location ID, serial, current configuration / number of configurations, re-enumeration at the same location (the screen-capture mode switch), and 10 s after each iOS USB device appears a check that there are at least as many connected iOS AVCaptureDevices as iOS USB devices (warning if not). The USB serial cannot be matched to a capture device: its `uniqueID` is a random UUID. |
| `[capture]` | AVCaptureSession: input ports, output connections, start/stop, runtime errors, unexpected stops, "running 10 s without any media" (a warning; the session stays open unless another process held the device before attach), interruptions, retries (1 s, 2 s, 4 s, then give up), periodic stats (fps arriving / shown, frames, drops, level) every 10 s. |
| `[video]` | Video format changes (rotation shows up here), first frame, `no frames for 3s (static screen or stall)` (counted from when `startRunning` returned) and resume, renderer failures. Note: the iPhone stops sending frames while its screen is static, so a stall warning alone is not an error. |
| `[audio]` | Audio format, default output device (and changes), first buffer, 3 s audio stall, renderer flushes, mute. |
| `[sync]` | AVSampleBufferRenderSynchronizer anchoring and A/V stats every 10 s: playout delay, audio/video lead vs. the timeline, arrival latency of each stream (source skew), render offset (video behind audio), audio-lead drift in ms/min, re-anchors (including lowering the playout delay). |
| `[sys]` | The `log stream` child itself (started, header line, stderr, unexpected exit, oversized lines dropped). Events with invalid UTF-8 or lone UTF-16 surrogates are kept (bad characters shown as U+FFFD). |
| `[sys:<process>]` | System log events, e.g. `[sys:usbmuxd]`, `[sys:iOSScreenCaptureAssistant]`, or any process logging to subsystem `com.apple.cmio*` (`{subsystem:category}` shown). The event's own timestamp is in parentheses. `<private>` redaction is expected. |
| `[selftest]` | Self-test steps (`PASS`/`FAIL`) and the result. |
| `[sys:screencap]` | Only in `--selftest`: the self-test's own `os_log` marker (subsystem `com.apple.cmio.screencap-selftest`) coming back through `log stream`. |

## How it works

1. Sets `kCMIOHardwarePropertyAllowScreenCaptureDevices = 1`; iOS devices then
   re-enumerate on USB into their screen-capture configuration and appear as a
   **muxed** `AVCaptureDevice` a few seconds later.
2. iOS devices are recognised by UID → CMIO device → DAL plug-in bundle ID.
   The picker lists only iOS devices; the first one is selected automatically.
   A second iOS device is added to the picker but never switched to automatically (the only
   automatic switch after a disconnect is the single-device rule in step 5).
3. One `AVCaptureDeviceInput` (muxed) feeds an `AVCaptureVideoDataOutput` and an
   `AVCaptureAudioDataOutput` on one serial data queue. Video goes to an
   `AVSampleBufferDisplayLayer` (via its `sampleBufferRenderer`), audio to an
   `AVSampleBufferAudioRenderer` (system default output); both are attached to one
   `AVSampleBufferRenderSynchronizer`.
4. Capture PTS are on the session's `synchronizationClock` (host time). On the
   first sample the synchronizer is anchored with
   `setRate:1 time:PTS atHostTime:hostTime(PTS) + playoutDelay` (≥100 ms, raised to
   cover the measured arrival latency), so audio and video with the same PTS render
   together. If the audio lead leaves `[0, delay+500 ms]` for >1 s (output-clock vs.
   capture-clock drift) or video arrives >100 ms late for >2 s, the timeline is
   re-anchored (rate-limited to once per 5 s) and logged. The playout delay is capped at
   1 s: once it has reached 1 s, late video no longer triggers a re-anchor (video then stays
   late and the `[sync]` render offset shows by how much). If the delay is more than 50 ms
   above what the current arrival latencies need for >10 s (e.g. after a latency spike), it
   is lowered by a re-anchor. Video frames are queued for the whole playout delay even when
   the renderer's `isReadyForMoreMediaData` hint says no (dropping them there made the picture
   run at a fraction of the frame rate); they are dropped only if the timeline is stopped or a
   frame is >1.5 s ahead. The video output is set to 420v (BGRA if 420v isn't offered). Frames
   that will be shown more than 50 ms after they arrive are copied
   into an app-owned IOSurface pixel-buffer pool first (only known uncompressed formats whose
   planes fit their allocation; anything else is queued uncopied), so holding them does not keep capture's
   own (small) buffer pool in use; capture-output drops are logged with their reason (INFO for
   the first of each reason per session, per-reason totals in the `[capture] stats` lines).
   The status bar shows arriving fps, displayed fps (renderer metrics, macOS 14.4+) and drops
   per second.
5. On disconnect the session is torn down. If the same capture `uniqueID` comes back it is
   reattached at once (gap logged). But the iOS capture `uniqueID` is a random UUID that
   usually changes on replug, and nothing (USB serial, location, name) links it to the old one,
   so the app follows one documented rule (SPEC Q9/Q17, the **single-device rule**). While the
   target is disconnected, the app adopts a capture device as the target on its own only when
   all of these hold:
   - exactly one iOS device is on USB, and exactly one iOS capture device is connected;
   - that capture device was not already connected beside the target (for at least 2 s) when
     the target vanished: such a device is another phone. A uid that appeared moments before
     the old one went is the same phone re-enumerating, and is not excluded;
   - neither the iOS USB devices nor the capture list have changed for 3 s (a timer re-checks
     when the 3 s are up). This keeps a passing state during a hub replug (one phone briefly
     between USB enumerations) from adopting the other phone.

   Adopting logs a WARN naming the old and new uid; the gap is logged as for a reconnect. In
   every other case it does not guess: all devices stay in the picker and the status asks you to
   pick, e.g. `Several iOS devices connected — pick one ("iPhone" disconnected)`. Picking a
   device always works. If USB monitoring failed to start, the USB count is unknown, so the app
   never adopts on its own and the status says so. Accepted limit: if two phones are both
   unplugged and only the *other* one comes back (alone on USB), it is adopted; nothing can tell
   it apart from yours. Start failures, runtime errors, a session that stops by itself, or a
   session that runs 10 s without a single video frame or audio sample *while CMIO showed
   another process holding the device before attach* retry after 1 s, 2 s, 4 s, then give up.
   Without another process, 10 s without media is only a warning and the session stays open
   (a locked or static iPhone screen sends nothing; frames appear when it changes). Reselecting
   the device, reconnecting it, waking the Mac, the device leaving the suspended state, or
   another app releasing it (while gave-up, a settled CMIO `DeviceIsRunningSomewhere` 1 —
   read ≥1.0 s after our own teardown and still 1 0.25 s later — followed by 0; at most 2 such
   re-arms until media flows) re-arms. Until the CMIO opt-in finishes and the first discovery
   is applied, the status reads "Loading iOS screen-capture support…" / "Searching for iOS
   devices…" rather than "No iOS device". Sleep and wake are logged; wake resets the retry counter.
6. **Window** (SPEC Q22–Q27):
   - The title bar is transparent and the video reaches the top edge. The close, minimize and
     zoom buttons fade out (0.2 s) when the mouse leaves the window and back in when it enters.
     Drag anywhere on the video to move the window.
   - **i** (no modifier; View › Hide/Show Controls & Log) hides the control strip and the log
     panel, so only the video shows. Logging carries on (file, stderr, and the hidden panel).
     Hiding keeps the video's height, sets the width from the video's aspect ratio (1170×2532
     before the first frame), and keeps the top-left corner, all within the screen. While hidden,
     resizing keeps the aspect ratio, and a rotation or a different device refits the window
     keeping its long edge. Showing again restores the exact frame and divider position.
   - Full screen: the green button or View › Enter Full Screen (⌃⌘F). The video is centred on
     black, **i** still toggles the panel without resizing, and leaving full screen restores the
     frame from before (hide-sized if you hid the panel in full screen).
   - Menus: screencap (About, Hide ⌘H, Quit ⌘Q); View (the **i** toggle, Mute ⇧⌘M, Enter Full
     Screen ⌃⌘F); Window (Minimize ⌘M, Zoom).
   - Remembered across launches: hidden/shown, the window frame, and the frame and divider from
     before hiding. The first launch shows the panel. Quitting in full screen relaunches at the
     frame leaving full screen would have given.
7. Device discovery and CMIO lookups run on a background queue; quitting stops the capture
   session and the `log` child off the main thread (at most 4 s, then the app exits anyway).

Source layout (`src/`): `Logger` (thread-safe non-blocking sinks, timeline), `Devices`
(CMIO/AVF/CoreAudio helpers), `USBMonitor` (IOKit), `SystemLogStreamer`
(`log stream` child + ndjson parsing), `AudioLevels` (RMS/peak dBFS),
`CaptureController` (session, renderers, synchronizer, stall/fps/meter,
reconnect), `AppDelegate` (window), `SelfTest`, `main.m` (flags).

## Manual test checklist (needs an iPhone)

Run from a terminal so stderr is visible:
`build/screencap.app/Contents/MacOS/screencap --log-level debug`

Optional, for extra system detail in a second terminal (not redacted beyond the
default, no sudo needed for an admin user):

```sh
/usr/bin/log stream --style compact --level debug --predicate \
  'process == "iOSScreenCaptureAssistant" OR process == "usbmuxd" OR subsystem BEGINSWITH "com.apple.cmio"'
```

1. **First launch / TCC** – allow Camera and Microphone (see *Camera / microphone permission* above for which app the prompt is for). Log shows `[app] TCC: camera access granted`; USB/CMIO lines from before you answered the prompt are already there. Deny once: the status bar says `Camera access denied …` and no attach/retry happens; then re-enable in System Settings. Rebuild with `make` and relaunch: no new prompt.
2. **Cold connect** – start the app with no iPhone, then plug in and unlock it (tap Trust if asked). Expect `[usb] ARRIVED "iPhone"`, possibly `REMOVED` + `re-enumerated at location … config x->y`, `[cmio] CMIO device added … iOSScreenCapture`, `[cmio] iOS device appeared` with formats, `[app] auto-selecting first iOS device`, `[capture] session running`, `[timeline]` milestones, `[video] first video frame`, `[audio] first audio buffer`.
3. **Video** – the iPhone screen shows in the window; the status shows `NN fps (NN shown)` with both numbers close and no `dropped/s`. Leave the phone screen static: within ~3 s `[video] no frames for 3s (static screen or stall)` and the status bar says so; touch the screen: `frames resumed after …`.
4. **Rotation** – rotate the phone: `[video] video format: WxH` changes and the picture keeps its aspect ratio.
5. **Audio** – play something on the phone: sound on the Mac's default output, level meter moves, `[capture] stats … level rms/peak`. Move the volume slider and toggle Mute. Switch the Mac's output device in Control Center: `[audio] system default output changed -> …`, sound follows.
6. **A/V sync** – play a video with a clap/beat; picture and sound should line up. Check `[sync] a/v:` lines every 10 s (render offset near 0, small drift, re-anchors 0 or rare). Leave it running ≥15 min and check drift/re-anchor lines.
7. **Unplug / replug** (single-device rule, only this phone connected) – unplug while running: `[app] "iPhone" disconnected while running; will reattach when it reappears, or when it is the only iOS device on USB`, and the status (also centred over the video area) reads `"iPhone" disconnected — waiting to reattach`. Replug: on USB arrival the status reads `"iPhone" disconnected — iOS device on USB — waiting for screen-capture device…`. When the capture device appears:
   - with the same uid: `reappeared after N.NNs gap; reattaching` at once;
   - with a new uid (usual): `[app] one iOS device on USB and one iOS capture device … adopting it if nothing changes for 3s`, status `… one iOS device on USB; reattaching to it if nothing changes…`, then about 3 s later the WARN `… did not reappear; exactly one iOS device is on USB and one iOS capture device … is connected (unchanged for 3s), so it is adopted as the same phone`, then `reappeared after N.NNs gap; reattaching`.

   Video resumes without touching the UI. Also try a quick unplug/replug (under 3 s) and a replug through a hub. Note in the log whether the new capture uid appears before or after the old one is removed.
8. **Lock the phone** while running: note what `[cmio]` (`suspended` changes), `[video]` and `[sys:…]` report. Also start the app with the phone locked: after 10 s expect the WARN `running 10s without any video frame or audio sample (CMIO DeviceIsRunningSomewhere=0 before attach); keeping it open`, no retries, and video as soon as the phone is unlocked.
9. **Second iOS device** (if available):
   - Plug it in while the first is running: it appears in the picker with `additional iOS device … (not switching …)`. Select it manually and confirm it switches.
   - Two phones connected, unplug the target: the other one is **not** adopted. The status reads `"iPhone" disconnected — pick a device in the picker, or reconnect it`, and the log has `not reattaching "iPhone" automatically: … (it was already connected next to the target, so it is another phone)`.
   - Replug the target (new uid) while the other is still connected: the status reads `Several iOS devices connected — pick one ("iPhone" disconnected)`; nothing switches until you pick.
   - Both on a hub, replug the hub: the app must not end up on the other phone. Expect `Several iOS devices connected — pick one`, or the original phone if its own uid came back.
   - Plug in an untrusted or locked second device while the target is disconnected: no automatic reattach until it is unplugged, then about 3 s later the target is adopted.
10. **No AVCaptureDevice** – e.g. untrusted/locked phone: after 10 s expect `[usb] "iPhone" (location …) has been on USB for 10s but only 0 of 1 iOS USB device(s) have an iOS AVCaptureDevice …` plus `[sys:usbmuxd]` / `[sys:iOSScreenCaptureAssistant]` context.
11. **Busy device** – open QuickTime's New Movie Recording on the same phone first, then screencap: `inUseByAnotherApp` stays 0 here; check `[cmio] … DeviceIsRunningSomewhere=1 before attach — another process …`, then either runtime errors or `running 10s without any video frame or audio sample, and another process held the device before attach … treating as a failed start`, and the retry/give-up sequence (`retry 1/3 in 1s`, … `giving up`). Close QuickTime's recording window: `released by the other process (… 1 -> 0); trying again` and video starts.
12. **Sleep / wake** – sleep the Mac while running and wake it: `[app] system will sleep` / `system did wake`, and the session recovers (or retries) without reselecting.
13. **Quit** (Cmd-Q or Ctrl-C in the terminal): the window closes promptly, `[sys] log stream stopped`, and `pgrep -fl "log stream"` shows no leftover child. Attach the newest `~/Library/Logs/screencap/*.log` to any bug report.
14. **Window, panel, full screen (Q22–Q27)** (no phone needed for most of it):
    - Press **i** with each control focused in turn (device picker, volume slider, Mute box, log text). Each time the panel toggles, no "i" is typed anywhere and nothing beeps. The View menu item title flips between Hide and Show.
    - Hide with a portrait phone: the window becomes video-shaped (about 0.46:1) with no black bars, the top-left corner stays put, and the hide animation shrinks the window around the video without the video first jumping to a larger letterboxed size. Resize by hand: the aspect stays locked. Rotate the phone: the window refits, keeping its long edge. Rotate back: the original size returns. Zoom (Window › Zoom) gives the largest video-shaped frame.
    - Show again: exactly the earlier frame and divider position, and resizing is free again.
    - Disconnect the phone while hidden: the window keeps its size and shows the status text centred over black.
    - Traffic lights: they fade out when the mouse leaves the window and back in when it enters, including right after launch and after switching apps. Drag the window by the video.
    - Full screen with ⌃⌘F and with the green button: video centred on black. **i** toggles the panel without resizing. Then:
      - hide in full screen, leave it: the window is hide-sized from the video height before full screen;
      - show again: the frame and divider from before full screen;
      - hidden before entering, show in full screen, leave: the pre-hide frame and divider.
    - Persistence: quit while hidden and relaunch: still hidden and video-shaped. Show: the pre-hide frame. Quit while in full screen (also after hiding in it) and relaunch: the frame that leaving full screen would have given, hide-sized if hidden. Delete the app's defaults (`defaults delete local.screencap`) and launch: the panel is shown.
    - Menus: screencap › About/Hide/Quit, View › Hide Controls & Log (i), Mute (⇧⌘M; its check mark follows the Mute box), Enter Full Screen (⌃⌘F), Window › Minimize (⌘M)/Zoom. No tab-bar items.
15. **Unread stderr** – run `build/screencap.app/Contents/MacOS/screencap 2>&1 | less`, don't scroll for a minute: the window stays responsive. Quit `less`: the app keeps running (`[app] stderr closed` in the log file).

## Known limits

- Recording is out of scope.
- If the app is killed with SIGKILL/crashes, the `log stream` child exits on its next write (SIGPIPE), not immediately.

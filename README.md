# Screen Recorder

A macOS app that records the screen, the Mac's sound and your voice.
The video is compressed while recording, so files are small and ready as soon as you press Stop.

- Quality from 240p to 1080p, at 15, 30 or 60 fps
- Choose **Off** for system audio only or **Follow call** to include your voice during a verified unmuted call
- After Stop you choose the file name and folder; the result is an MP4
- Can be stopped from the menu bar while the window is hidden
- Cancelled or interrupted recordings stay in a "Not saved yet" list, also after a crash
- If a recording is damaged, what can be read is saved and the original tracks are kept
- Only the chosen screen is ever recorded; if it is disconnected, recording it continues when it's back

## Install

Each push to `main` builds an installer for Apple Silicon: open the latest successful run on the
[Actions page](https://github.com/alexbeatnik/ScreenRecorder/actions/workflows/build.yml) while signed in
to GitHub, download **ScreenRecorder-installer** and open the `.pkg` inside. It isn't notarized by Apple,
so allow it in System Settings → Privacy & Security when macOS blocks it.

`./build-installer.sh` makes the same installer locally, after `./build-app.sh`.

## Build

Requires a Mac with Swift 5.9 or later and `brew install ffmpeg`.

```bash
./build-app.sh
open ScreenRecorder.app
```

The script puts ffmpeg inside the app, so the Mac that runs it doesn't need Homebrew.
The result works on the building Mac's architecture and macOS version or later.

macOS asks for Screen Recording access on first use. Follow call also needs Microphone and
Accessibility access. Reopen the app after allowing Screen Recording. The app is signed ad hoc, so macOS asks again after every rebuild.

## Test

```bash
swift test
```

The tests run the real ffmpeg, but don't record the screen or the microphone.

## How it works

| File | Role |
| --- | --- |
| `Recording.swift` | ScreenCaptureKit capture, reconnecting after interruptions |
| `SavedRecording.swift` | Checks, joins and saves the finished tracks |
| `VideoTrack.swift` | Scales pictures and writes them at a constant frame rate |
| `AudioTrack.swift` | Mixes system sound and microphone into one stereo track by capture time |
| `Microphone.swift` | Opens only the input verified for a call and closes it when verification expires |
| `VoiceGate.swift` | Releases audio only after a later unmuted check |
| `MeetingMonitor.swift` | Reads the mute state of a Zoom, Meet or Teams call |
| `CallInput.swift` | Matches active Core Audio inputs to a calling app and device |
| `CallTracker.swift` | Rejects ambiguous or stale observations |
| `TrackEncoder.swift` | One ffmpeg process per track, fed through a pipe |
| `RecorderModel.swift`, `RecorderView.swift`, `ScreenRecorderApp.swift` | State and interface |

Video is H.264 (`libx264 -preset medium -crf 27`) and sound is AAC at 96 kbit/s. Constant quality keeps
text sharp while a still screen takes almost no space.

Each track is encoded to its own Matroska file in
`~/Library/Application Support/ScreenRecorder/Unsaved`, which stays readable after a crash. Saving joins
them into an MP4 without encoding again.

Both tracks run on the Mac's host clock from the first picture. Missing pictures repeat the last one and
missing sound becomes silence, so sound and picture stay together through gaps and interruptions.

### Following a call

**Off** is the default and leaves the microphone closed. An old **On** preference is treated as **Off**.
**Follow call** checks for one active input belonging to a supported calling app or its helper.
It uses Accessibility to look for one enabled mute control in that app. Only an unmuted
result lets the recorder start its own capture session on the same device. There is no fallback
to the Mac's default input. This requires Microphone and Accessibility permission.

Choose **Test mic** while idle to see the call microphone level for up to a minute.
The test uses the same checks as recording. It saves no sound and does not capture the screen.

The recorder checks about five times a second during recording. A muted, missing or ambiguous
control, a change of device, or a failed check clears pending voice samples. A separate timeout
closes capture if checks stall for 0.65 seconds. Only audio confirmed by a later check can reach
the mix. The unconfirmed tail is discarded even at Stop. System audio and video continue.

### Known limits

- Mute is inferred from the call interface. A brief or delayed change between checks can go
  undetected. Use **Off** if the microphone must never be opened.
- Keep the meeting tab and mute control visible. Some web apps, shared browser audio processes,
  unsupported languages and devices cannot be matched reliably. In those cases voice stays off.
- The start and end of speech can be clipped around mute changes and Stop.
- The **Test mic** meter was checked in a live Zoom Workplace meeting on macOS with the
  built-in microphone. It showed a signal after unmuting and returned to zero when muted.
  This check did not save a recording. Meet and Teams have not been verified in live calls.
- Without headphones the microphone also picks up the speakers.
- Only whole displays can be recorded.

## Bundled software

A built app contains Homebrew's ffmpeg and x264, which are licensed under the GPL. License texts are copied
to `Contents/Resources/Licenses`. Anyone distributing the app has to follow those licenses.

# Screen Recorder

A macOS app that records the screen, the Mac's sound and your voice.
The video is compressed while recording, so files are small and ready as soon as you press Stop.

- Quality from 240p to 1080p, at 15, 30 or 60 fps
- Microphone: off, on, or **Follow call**, which records your voice only while you're unmuted in Zoom,
  Google Meet or Microsoft Teams, in the apps or in a browser
- After Stop you choose the file name and folder; the result is an MP4
- Can be stopped from the menu bar while the window is hidden
- Cancelled or interrupted recordings stay in a "Not saved yet" list, also after a crash

## Build

Requires a Mac with Swift 5.9 or later and `brew install ffmpeg`.

```bash
./build-app.sh
open ScreenRecorder.app
```

The script puts ffmpeg inside the app, so the Mac that runs it doesn't need Homebrew.
The result works on the building Mac's architecture and macOS version or later.

macOS asks for Screen Recording and Microphone access on first use, and for Accessibility in the
Follow call mode. Reopen the app after allowing Screen Recording. The app is signed ad hoc, so macOS asks again after every rebuild.

## How it works

| File | Role |
| --- | --- |
| `Recording.swift` | ScreenCaptureKit capture, reconnecting after interruptions; `SavedRecording` joins and saves the tracks |
| `VideoTrack.swift` | Scales pictures and writes them at a constant frame rate |
| `AudioTrack.swift` | Mixes system sound and microphone into one stereo track by capture time |
| `Microphone.swift` | Microphone capture, following devices as they come and go |
| `MeetingMonitor.swift` | Reads the mute state of a Zoom, Meet or Teams call |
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

Calling apps keep the microphone open while muted, so `MeetingMonitor` reads the label of the mute button
through macOS Accessibility four times a second: Zoom's menu bar, or the button on a Meet or Teams page.
Labels are matched in English, Ukrainian and Russian; Zoom's app works in any language it supports.
If no mute button can be found, the voice is not recorded and the window says so.

Sound is held back for 0.6 seconds so that the first word after unmuting isn't lost. Up to about half a
second from before unmuting can therefore be recorded too.

## Known limits

- **Follow call hasn't been tried in real calls yet**, only with an imitation of Zoom's menu and pages with
  the same button labels in Chrome. Teams, Safari and Firefox are untested.
- A Meet or Teams call in a background browser tab can't be read and keeps the state it was left in.
- Without headphones the microphone also picks up the speakers.
- Only whole displays can be recorded, not single windows.
- There are no automated tests yet.

## Bundled software

A built app contains Homebrew's ffmpeg and x264, which are licensed under the GPL. License texts are copied
to `Contents/Resources/Licenses`. Anyone distributing the app has to follow those licenses.

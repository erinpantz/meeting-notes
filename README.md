# Meeting Notes

A small macOS menu bar app that records your calls (Zoom, Google Meet, or anything else playing on
your Mac), transcribes them on your own computer with Whisper, and saves each transcript as a text
file in a folder of your choice. By default that's Google Drive > My Drive > Meeting Notes, where an
AI assistant with Drive access (such as Claude) can search them. It's free: no subscriptions and no
cloud transcription.

> **Please get consent before recording.** Tell the people on a call that you're recording it.
> Recording laws differ by place, and some US states and other countries require everyone on the
> call to agree. You are responsible for following the laws that apply to you.

## Requirements
- A Mac with Apple silicon (M1 or newer) running macOS Sonoma 14.4 or later.
- [Vibe](https://github.com/thewh1teagle/vibe) installed in `/Applications`, opened once, with a
  Whisper model downloaded (large-v3-turbo recommended). See the note on Vibe below.
- Optional: [Google Drive for desktop](https://www.google.com/drive/download/), so transcripts
  sync to your Drive. Without it they're saved to `~/Documents/Meeting Notes`.
- Optional: your Google (or other) calendar added in System Settings > Internet Accounts, so
  transcripts are named after the meeting.

## Using it
1. Click the menu bar icon, then **Start Recording**. The icon animates and shows a timer.
2. When the call ends, click it again, then **Stop and Transcribe**.
3. The transcript is named after the calendar event happening during the recording. If more than
   one event overlaps, a drop-down asks which one. With no event, it's named by date and time.
4. A "Transcript saved" notification appears when it's done. Click it to open the file.
   The audio is deleted once the transcript is saved.

**Never forget to record:** when Zoom starts using your microphone, or your browser does while a
Google Meet tab is open, a small "Record this meeting?" prompt appears in the top-right corner.
Recordings started during a call stop and transcribe automatically as soon as you leave the call (or within about 6 seconds of the call app releasing the mic)
ends. Turn this off with **Ask to Record Zoom and Meet Calls** in the menu. The first time a browser
call is detected, macOS asks to let Meeting Notes see your browser's tabs (it only looks for a
Meet address).

Other menu items: Recent Transcripts, Open Meeting Notes Folder, Transcribe an Audio File
(for Voice Memos or phone call recordings), Change Save Folder, Open at Login.

The first time you record, macOS asks for permission to use the microphone, record system audio
and read your calendar.

## How it works
- **Audio:** your voice comes from the microphone; everyone else comes from the sound your Mac plays
  (a Core Audio system audio tap). Both are built into macOS.
- **Transcription:** runs on your Mac using the Whisper engine and model that come with Vibe.
  Nothing is uploaded.
- **Speaker labels:** your mic and the computer's sound are transcribed separately, so each line is
  labeled by where it came from: your name or "Others". With laptop speakers your mic also hears the
  other person ("bleed"). Mic words that repeat what the computer played at about the same time are
  dropped. If the computer-sound transcript missed something (silence or a Whisper glitch) and the
  audio shows the mic was only hearing the speakers, those words are kept and labeled "Others".
  **Headphones remove the bleed problem entirely** and give the cleanest result. The label for you
  defaults to "Erin"; to change it, run:
  `defaults write com.erin.meetingnotes speakerName "Your Name"`
- **Cleanup:** Whisper is run without feeding earlier text back in (that is what makes it get stuck
  repeating one sentence). Any phrase still repeated back to back is reduced to one copy, and lines
  with no real words (". . . .", "um") are dropped. Optional: put the free Silero voice-activity model
  `ggml-silero-v5.1.2.bin` (from huggingface.co/ggml-org/whisper-vad) in
  `~/Library/Application Support/Meeting Notes/models` and Whisper skips silent stretches too.
- **Transcripts** are plain .txt files named `YYYY-MM-DD HHMM - Meeting name.txt`.
- **Working files** live in `~/Library/Application Support/Meeting Notes`. If a transcription
  fails, the audio stays there and is retried the next time the app opens.

## A note on Vibe
This app doesn't include its own transcription engine. It uses the `sona` engine and `ffmpeg` that
ship inside Vibe (`/Applications/vibe.app/Contents/MacOS`) and the model Vibe downloads. That keeps
the app tiny and free, but it means **a Vibe update that changes those parts could break
transcription**. If that happens, reinstall the Vibe version that worked, or update this app.

## Installing
Download the zip from the [latest release](../../releases/latest), unzip it, and move
**Meeting Notes.app** to your Applications folder. The app isn't from the App Store, so the
first time, right-click it and choose **Open**.

## Claude cleanup
After transcribing, the app asks Claude to fix mis-heard words, names and punctuation, using the
Claude Code command-line tool on this Mac (`claude`, signed in with your Claude plan, so no API key
or extra cost). Claude gets the transcript text only, no tools. Each part of its answer is checked
(same timestamps and speakers, about the same length); anything that doesn't pass keeps the original
text. The cleaned transcript is saved to your folder and the uncleaned one stays in
`~/Library/Application Support/Meeting Notes/Raw Transcripts`. Without Claude Code, or with
`defaults write com.erin.meetingnotes claudeCleanup -bool false`, this step is skipped.

## Troubleshooting transcripts
To keep a recording's audio for testing instead of deleting it, run
`defaults write com.erin.meetingnotes keepAudio -bool true`. Each recording then stays in
`~/Library/Application Support/Meeting Notes/Kept Audio` with a copy of its transcript. Re-run it with
`"/Applications/Meeting Notes.app/Contents/MacOS/MeetingNotes" --test-transcribe <system.caf> <mic.caf> <out-folder>`
(add `MEETINGNOTES_REUSE=1` in front to re-clean without transcribing again). Turn it off with
`defaults delete com.erin.meetingnotes keepAudio`.

## Building from source
Needs Apple's Command Line Tools (`xcode-select --install`). Run `./build.sh` in this folder. It
installs to `/Applications/Meeting Notes.app` (`./build.sh --no-install` only builds it, in `build/`).
`./Tests/run.sh` checks the transcript cleanup rules. The app icon (`AppIcon.icns`) is built from the Figma exports in `AppIcon/source` by
running `swift AppIcon/make-icns.swift`; the menu bar icons are the SVGs in `Icons`. Each rebuild makes macOS ask for the microphone
and system audio permissions again.

## License
[MIT](LICENSE)

See [CHANGELOG.md](CHANGELOG.md) for what changed in each version.

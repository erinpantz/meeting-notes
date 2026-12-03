# Meeting Recorder

Menu bar app (waveform icon) that records calls and saves transcripts to
Google Drive > My Drive > Meeting Notes, where Claude can search them.

## Using it
1. Click the waveform icon in the menu bar, then **Start Recording**. The icon turns red with a timer.
2. When the call ends, click it again, then **Stop and Transcribe**.
3. The transcript is named from the calendar event happening during the recording (from the Mac's
   Calendar app, so your Google account must be added there). With no event, it's named by date and time.
4. A notification says "Transcript saved" a few minutes later. Click it to open the file.
   The audio is deleted once the transcript is saved.

Other menu items: Recent Transcripts, Open Meeting Notes Folder, Transcribe an Audio File
(for Voice Memos or phone call recordings), Change Save Folder, Open at Login.

## How it works
- Your voice: the Mac's microphone. Everyone else: the sound your Mac plays (Core Audio system audio tap). Free, built into macOS.
- Transcription: the Whisper engine and large-v3-turbo model that come with Vibe (`/Applications/vibe.app`). Runs on your Mac, nothing uploaded. If Vibe is removed, transcription stops working.
- Speaker labels: your mic and the computer sound are transcribed separately, so each line is labeled by where it came from. Any mic lines that repeat what the computer just played are dropped. Headphones still give the cleanest result.
- Transcripts are plain .txt files named `YYYY-MM-DD HHMM - Meeting name.txt`.
- Working files live in `~/Library/Application Support/Meeting Recorder`. If a transcription fails, the audio stays there and is retried the next time the app opens.

## Rebuilding
Run `./build.sh` in this folder. It installs to `~/Applications/Meeting Recorder.app`.
Note: each rebuild makes macOS ask for microphone/system-audio permission again.

# Changelog

## v1.2: Much cleaner transcripts (December 10, 2026)

Tested on a synthetic two-voice call, a real 35-minute Google Meet call on laptop speakers, and a
YouTube test.

### Whisper no longer gets stuck repeating itself
- **Cause:** Whisper fed what it had just written back in as context, so one phrase could repeat
  for minutes ("30% of my outbound activities." 938 times in one call) and the real speech in that
  stretch was lost.
- **Voice detection:** the free Silero voice-activity model (`ggml-silero-v5.1.2.bin`, in
  `~/Library/Application Support/Meeting Notes/models`) makes Whisper transcribe only the stretches
  with speech, each on its own, so silence can't start a loop.
- **Less context:** with voice detection, Whisper keeps only 64 tokens of earlier text plus a short
  punctuated example sentence (enough for punctuation, too little to loop). Without the model,
  context is turned off.
- **Safety net:** any phrase repeated back to back is cut to one copy, including a cut-off last
  copy. A phrase caught looping is also removed if it comes back within 5 minutes.
- **Filler:** lines with no real words (". . . . .", "Um . . . And, um") are dropped, and Whisper's
  ". . ." pauses become "…".

### Fewer speaker mix-ups with laptop speakers
- **Text check:** mic words that repeat what the other person said at about the same time are
  speaker "bleed" and are dropped from your lines (3+ words anywhere, 2 at the edge of a sentence,
  1 when the audio agrees).
- **Audio check:** the app measures how loud and how late the speakers show up in your mic. Where
  the other side's transcript has nothing usable (a loop or silence) and the audio shows the mic was
  only hearing the speakers, those words are kept and labeled "Others" instead of being lost.
- **Word-level labels:** Whisper now returns a time for each word, so a line can be split between
  you and the other person instead of being labeled all one way. Word times are also moved onto
  the audio where Whisper had spread them over silence.
- **Headphones still give the best result:** they remove the bleed problem entirely.
- Echo cancellation stays off (it silenced the system audio in v1.0 testing).

### Easier to read
- **Punctuation and capitals:** about twice as much punctuation as before; sentence starts and "I"
  are capitalized; a line that continues the previous line's sentence keeps its lowercase start.
- **Conversation order:** long sentences are cut into stretches of a few seconds and both sides are
  interleaved by when each stretch was said (before, a 20-second sentence pushed everything said
  during it to after it).
- **Smoother turns:** a short "Okay." or "Yeah" said in the middle of the other person's sentence
  waits until that sentence finishes, at most 3 seconds.

### Claude cleanup (automatic)
- After Whisper, Claude fixes mis-heard words, names and punctuation, using the Claude Code
  command-line tool on this Mac (`claude -p`, signed in with your Claude plan: no API key, no extra
  cost). Claude gets only the text, no tools, and is told never to summarize, add or remove content.
  The meeting title and invitees help with names.
- Long transcripts go in chunks (3 at a time). Each chunk's answer must keep every timestamp and
  speaker and stay within 15% of the original length; a chunk that fails twice keeps its original
  text, so a transcript is never lost or shortened.
- The cleaned transcript is saved to your folder with a "Cleaned up by Claude" header line; the
  uncleaned one stays in `~/Library/Application Support/Meeting Notes/Raw Transcripts`.
- Also applies to "Transcribe an Audio File…". Turn off with
  `defaults write com.erin.meetingnotes claudeCleanup -bool false`.
- The transcript header now names the Whisper model actually used.

### For testing
- `defaults write com.erin.meetingnotes keepAudio -bool true` keeps each recording's audio in
  `Kept Audio` instead of deleting it.
- `--test-transcribe` saves Whisper's raw output; `MEETINGNOTES_REUSE=1` re-cleans without
  transcribing again, `MEETINGNOTES_CLAUDE=1` adds the Claude pass, `MEETINGNOTES_MODEL` picks a model.
- `./Tests/run.sh` checks the cleanup rules; `./Tests/run.sh replay <transcript>` re-cleans an old
  transcript's text. `./build.sh --no-install` builds without installing.

### Tried and not adopted
- **Whisper large-v3** (the full model): 2.5 times slower (11 vs 4.3 minutes for a 35-minute call)
  and not clearly more accurate on a real call; it produced more repeat stretches. The app stays on
  large-v3-turbo.

## v1.1 (December 4, 2026)
Renamed to Meeting Notes; "Record this meeting?" prompt for Zoom and Google Meet; auto-stop after
the call; new icons.

## v1.0 (December 3, 2026)
First version: records mic and system audio, transcribes locally with Whisper, saves to Google Drive.

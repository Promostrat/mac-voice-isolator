# Ideas parking lot

Triage at the next milestone. Not in the build queue unless Caleb says "now".

- **"Check my setup" in the app** (Caleb, 10 Dec 2026): analyse a short recording of the room and of
  your speech, then advise on input gain, hardware noise cancelling, macOS mic mode and enrolment
  quality, and say where a problem lies (setup, sample, or model). Builds on the record-once,
  replay-many bench.
- **Idle timeout for the warm models** (Caleb, 10 Dec 2026): drop the loaded models after a long
  unused spell (about 2 h), resetting the timer on each use. Only saves ~165 MB of memory; costs a
  clipped first dictation after each timeout.
- **Gate instead of (or before) separation** (10 Dec 2026, after Caleb asked whether a rewrite or
  other models would help): his problem is colleagues transcribed during his pauses. A level gate
  (collar mic hears him far louder) and/or a speaker-verified gate (speaker embedding every ~0.5 s vs
  his training, silence when it isn't him) are far cheaper than VoxLock's continuous separation.
  Plan: add both as extra configurations in the replay report, compare on his real office audio
  (leaked words, onset/tail, CPU), then refactor the processing core around the winner. Caleb is open
  to a rebuild or different models if the evidence supports it.
- **Step down when the Mac is too busy** (Caleb, 10 Dec 2026): if processing starts falling behind,
  switch the heavy parts off for the rest of that dictation so the transcription stays clean.
  Proposed shape: step down one level, not straight to no filtering (voice filter or speaker gate +
  voice filter → Speaker gate; Speaker gate → Level gate, ~1% CPU). Trigger on sustained slowness
  (e.g. several slow chunks or a dropout within a few seconds), not one spike. Loud, not silent: red
  icon and a panel line for that dictation, a log line, and the session summary records it. Back to
  the chosen mode at the next dictation. Caleb, 10 Dec 2026: build after the replay report, and only
  if it shows the Speaker gate falling behind.

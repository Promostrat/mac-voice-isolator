# Ideas parking lot

Triage at the next milestone. Not in the build queue unless Caleb says "now".

- **"Check my setup" in the app** (Caleb, 10 Dec 2026): analyse a short recording of the room and of
  your speech, then advise on input gain, hardware noise cancelling, macOS mic mode and enrolment
  quality, and say where a problem lies (setup, sample, or model). Builds on the record-once,
  replay-many bench.
- **Idle timeout for the warm models** (Caleb, 10 Dec 2026): drop the loaded models after a long
  unused spell (about 2 h), resetting the timer on each use. Only saves ~165 MB of memory; costs a
  clipped first dictation after each timeout.
- **Level gate as a safety net:** the collar mic hears Caleb far louder than colleagues, so a gate
  keyed on level could back up VoxLock when voices sound alike.

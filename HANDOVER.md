# Mac Voice Isolator (Promostrat fork): handover

Last audited: v1.1.2 · 2026-12-10 · adoption session (Claude Opus 5.5, MacBook Pro)

## Start here
- **What this is:** Caleb's fork of `ilirhushi/mac-voice-isolator`, a menu bar app plus CoreAudio virtual mic that
  removes other voices (VoxLock, trained on your voice) and noise (DPDFNet) locally. Purpose here: clean input for
  Raycast Dictation in a shared office, so colleagues aren't transcribed during his pauses.
- **State right now:** v1.1.2 built from source and installed on the MacBook Pro (driver plus app). Pass-through and the
  VoxLock path verified end to end with a recorder on the virtual mic. Caleb has not enrolled his voice or tried Raycast yet.
- **The next step:** Caleb enrols (Train my voice, Hollyland, quiet room), picks Voice Isolator Microphone in Raycast and
  uses it for a while. Then review his saved diagnostics together (Settings > Save full log), then build the
  record-once, replay-many bench (approved 10 Dec).
- **Waiting on Caleb:** enrolment, the Raycast mic choice, and a ~2 min raw office recording for the bench.

## The brief (current)
- Goal: adopt the app as a locally managed fork and validate "Only my voice" for Raycast dictation. Adoption and
  validation, not a redesign (Caleb, 10 Dec 2026).
- Must: own fork as `origin`, upstream kept as fetch-only `upstream`; history, licence and attribution kept; security
  review before privileged install; documented uninstall; loud failure instead of silent unfiltered pass-through.
- Must not: push to upstream; add dependencies or scope without need.
- Baseline config: Hollyland NC off, macOS mic mode Standard, Hollyland gain default, DPDFNet off, VoxLock on, 40 ms,
  0 dB, enrolment on the Hollyland in a quiet room.
- Quality bar: colleagues suppressed in long pauses without clipping the start or end of his words.

### Changes to the brief
- 2026-12-10 **Voice training per mic; red icon; diagnostics export; review logs after real use** (Caleb). Mic fallback
  is fine on its own; only an untrained mic with "Only my voice" on is a problem.
- 2026-12-10 **Models unload after 1 h unused** (was: kept for the app's life). Caleb chose it.
- 2026-12-10 **Fix dropouts with priority plus a bigger buffer; then build the replay bench** (Caleb's answers).
- 2026-12-10 **Menu bar icon must match other icons' size** (Caleb: "bothers me a great deal").

## Roadmap
### Built
- Per-mic voice training, red alert icon, diagnostics file plus Markdown export in Settings, session summaries (v1.1.2)
- Fork set-up, baseline tag `baseline-upstream-v1.1.0`, security review (`docs/fork/SECURITY-REVIEW.md`) (v1.1.1)
- App fixes, listed in `docs/fork/CHANGES.md`: warm models with 1 h idle drop, 4 VoxLock threads, +40 ms cushion,
  loud warnings, idle-CPU fix (31% to 0.1%), menu bar icon size, local diagnostics log, Developer ID signing option (v1.1.1)
### In progress
- nothing
### Blocked
- Real-voice validation — needs Caleb's enrolment and office use — since 2026-12-10
### Still to build
1. **Next:** replay bench (CLI, uses the app's own processing code): colleague bleed in pauses, onset/tail clipping,
   level, leaked words via on-device transcription. Built only after Caleb's go, which he gave on 10 Dec.
2. At the log review: remove the worker-thread raise (it can't reach ONNX Runtime's workers) or replace it.
3. Mac mini install (same steps; needs its own password step).
### Later / ideas parked
- See `docs/ideas.md` ("Check my setup" in the app, level gate).

## Decisions that shape the code
- 2026-12-10 Keep the project's own driver, not Loopback: the driver reports how many apps listen, which drives the
  "mic only open when used" feature; Loopback can't. Loopback stays useful for monitoring only.
- 2026-12-10 Driver untouched (bundle ID and UID as upstream) so upstream merges stay easy.
- 2026-12-10 CoreML provider tried: not compiled into sherpa-onnx's static runtime, silently falls back to CPU.

## Project map
| Path | What's there |
|---|---|
| `App/Sources/VoiceIsolator/` | Swift app: `AppController` (state, warnings), `Processor` (model thread, `ModelCache`), `AudioPipeline`, UI |
| `App/Sources/CAudioIO/` | C realtime rings, AUHAL callbacks, worker-thread priority helper |
| `Driver/` | HAL virtual mic (libASPL) |
| `scripts/` | `build.sh`, `install.sh`, `uninstall.sh`, `fetch-deps.sh` |
| `docs/fork/` | security review, fork change log |
| `VERSION` | fork version, stamped into the app by `build.sh` |

## Environment and what a fresh clone is missing
| Name | What it's for | Where it's set | Required? | Status |
|---|---|---|---|---|
| `CODESIGN_IDENTITY` | certificate SHA-1 to sign the app (keeps mic permission across rebuilds) | env, or git-ignored `.signing-identity` | optional (ad-hoc otherwise) | set on MacBook Pro (Developer ID) |

Git-ignored and recreated by `scripts/fetch-deps.sh`: `Vendor/`, `App/Vendor/`, `.downloads/`. Build output: `build/`.

## Known issues and gotchas
- VoxLock is CPU heavy: ~62% of real time at 40 ms on an M1 Pro (4 threads). On a very busy Mac it can still fall
  behind; the app then shows "Processing can't keep up".
- The worker-thread priority raise (`vi_threads_boost_new`) can't reach ONNX Runtime's workers: thread snapshot shows only
  the main thread as a plain thread. Harmless; to be removed at the log review.
- Diagnostics buttons in Settings compile and the log file is verified; the buttons themselves weren't clicked in testing.
- Mic opens only when an app uses the virtual mic, so the first ~0.3 s after Raycast starts listening isn't captured.
- Suppression depends on voice similarity: a synthetic voice like "me" leaked through in the offline test.
- zsh shadows `log`: use `/usr/bin/log show --predicate 'subsystem == "agency.prompt-digital.VoiceIsolator"'`.
- If Voice Isolator Microphone becomes the system default input, pick the Hollyland explicitly in the app.

## Recent sessions
- 2026-12-10 (v1.1.2): per-mic training, red icon, diagnostics export; tested migration, filter on, red state on an
  untrained mic. Left: Caleb's real use, then the log review.
- 2026-12-10 (v1.1.1): forked, reviewed, built, installed driver and app on the MacBook Pro; reliability fixes; offline
  and end-to-end tests with synthetic voices. Left: Caleb's enrolment and Raycast test, replay bench, Mac mini.

## Open questions
- For Caleb: keep the mic open while the app runs (no start clipping, orange mic dot always on)? Default: no, as upstream.

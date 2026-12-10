# Mac Voice Isolator (Promostrat fork): handover

Last audited: v1.3.0 · 2026-12-10 · adoption session (Claude Opus 5.5, MacBook Pro)

## Start here
- **What this is:** Caleb's fork of `ilirhushi/mac-voice-isolator`, a menu bar app plus CoreAudio virtual mic that
  removes other voices (VoxLock, trained on your voice) and noise (DPDFNet) locally. Purpose here: clean input for
  Raycast Dictation in a shared office, so colleagues aren't transcribed during his pauses.
- **State right now:** v1.2.0 installed on the MacBook Pro: replay report and voice gates; "Only my voice" now defaults
  to the Speaker gate (0 colleague words leaked on the synthetic replay, ~20% of a core while talking, ~0.3% idle).
  Caleb trained his voice on the Hollyland (level −44 dBFS, low but valid).
- **First replay report (10 Dec, on his Desktop, "Mac Voice Isolator replay report 2026-12-10 1730"):** the audio was
  office background from the stuck-listener session, a mix of Caleb and two colleagues who also dictate a lot (Caleb's
  words). Key finding: the voice match can't tell them apart. One continuous sentence was split across "you" and
  "others"; similarities were 0.19 to 0.58 around a 0.45 threshold. So the report's labels, leaked-word counts and
  "best setting" advice are unreliable. Speaker gate output kept fragments of that speech and dropped others. Level
  gate passed almost everything (all stretches −41 to −48 dBFS, near his trained −45, so level can't separate them
  either). Input level is low (peaks −28 dBFS).
- **1.3.0 installed (10 Dec, evening):** mic hidden while the app is closed (verified live), clip meter, 30 s training
  with a quality score and personal threshold, live voice-match readout, honest report. Caleb confirmed the T3 Code
  sentence in the first report was his.
- **The next step (next week):** Caleb turns the Hollyland gain up (watch the Clipped flag) and retrains (30 s); checks
  the training score in Settings; watches the live readout while colleagues talk; then a fresh replay report. Ideally a
  recording where he marks which parts are his, to judge the voice match against the truth.
- **Waiting on Caleb:** next week's session; listening to `raw-audio.wav` to say which parts are his, if he wants to.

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
- 2026-12-10 **Hide the virtual mic when the app isn't running** (Caleb: "if the app's not open, nothing can be listening
  to it"). Quitting the app left Voice Isolator Microphone visible, so apps kept reading silence from it. Needs a
  driver change (first one; upstream-compat cost accepted for this) and a driver reinstall. Next priority, next week.
- 2026-12-10 **Busy-Mac step-down** parked in `docs/ideas.md`; build only if a report shows the gate falling behind.
- 2026-12-10 **Cheaper gate approaches instead of always-on separation** (Caleb: "we'll just go with the cheaper
  approaches", after the Neural Engine route proved unworkable). Open to a rebuild or other models on evidence.
- 2026-12-10 **Replay report in the app** (Caleb's design: rolling 2 min of dictation, button at 2:00, raw audio on
  disk under a disguised name, WAV saved with the report, Parakeet word counts and speaker recognition).
- 2026-12-10 **Icon always the plain waveform circle, red only on a problem** (Caleb).
- 2026-12-10 **Voice training per mic; red icon; diagnostics export; review logs after real use** (Caleb). Mic fallback
  is fine on its own; only an untrained mic with "Only my voice" on is a problem.
- 2026-12-10 **Models unload after 1 h unused** (was: kept for the app's life). Caleb chose it.
- 2026-12-10 **Fix dropouts with priority plus a bigger buffer; then build the replay bench** (Caleb's answers).
- 2026-12-10 **Menu bar icon must match other icons' size** (Caleb: "bothers me a great deal").

## Roadmap
### Built
- Mic hidden while app closed (driver heartbeat), clip meter, 30 s training + quality score + personal threshold,
  live readout, report separability warning, report keeps mid-run dictation (v1.3.0)
- Replay report, voice gates (level, speaker, speaker + voice filter), Speaker gate default, phantom-listener fix,
  plain icon (v1.2.0)
- Per-mic voice training, red alert icon, diagnostics file plus Markdown export in Settings, session summaries (v1.1.2)
- Fork set-up, baseline tag `baseline-upstream-v1.1.0`, security review (`docs/fork/SECURITY-REVIEW.md`) (v1.1.1)
- App fixes, listed in `docs/fork/CHANGES.md`: warm models with 1 h idle drop, 4 VoxLock threads, +40 ms cushion,
  loud warnings, idle-CPU fix (31% to 0.1%), menu bar icon size, local diagnostics log, Developer ID signing option (v1.1.1)
### In progress
- nothing
### Blocked
- Real-voice validation — needs Caleb's enrolment and office use — since 2026-12-10
### Still to build
1. **Next:** a labelled test recording ("Check my setup", docs/ideas.md) if the readout and report stay ambiguous.
2. Reconsider the default mode: the Speaker gate is unproven on his real voice (first report: voice match unreliable).
3. At the log review: remove the worker-thread raise (it can't reach ONNX Runtime's workers) or replace it.
4. Refactor the processing core around the mode his replay report picks (see docs/ideas.md).
5. Mac mini install (same steps; needs its own password step).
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
| `Driver/` | HAL virtual mic (libASPL); heartbeat: device exists only while the app pings it |
| `scripts/` | `build.sh`, `install.sh`, `uninstall.sh`, `fetch-deps.sh` |
| `docs/fork/` | security review, fork change log |
| `VERSION` | fork version, stamped into the app by `build.sh` |

## Environment and what a fresh clone is missing
| Name | What it's for | Where it's set | Required? | Status |
|---|---|---|---|---|
| `CODESIGN_IDENTITY` | certificate SHA-1 to sign the app (keeps mic permission across rebuilds) | env, or git-ignored `.signing-identity` | optional (ad-hoc otherwise) | set on MacBook Pro (Developer ID) |

Git-ignored and recreated by `scripts/fetch-deps.sh`: `Vendor/`, `App/Vendor/`, `.downloads/`. Build output: `build/`.

## Known issues and gotchas
- Neural Engine/CoreML route tested 10 Dec: VoxLock runs ~6x slower and outputs NaN; not viable without re-exporting
  the model (days, high risk).
- Driver and app must be installed together: the new driver shows no mic until the app pings it.
- Gates delay audio 0.3 s: if an app stops reading right after the last word, that last 0.3 s is lost.
- Speaker gate: the first 0.5 s of fresh speech is let through on level alone, so a colleague as loud as Caleb leaks
  ~0.17 s at each start. Real office numbers still unknown.
- A full replay report on one thread takes minutes (16 min on a heavily loaded Mac with the old config set).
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
- 2026-12-10 (late, v1.3.0): two builders + adversarial review (no Critical; fix round done); installed and tested live.
- 2026-12-10 (evening): first real replay report (747 s on a very busy Mac); voice match unreliable on office audio;
  Caleb asked for the virtual mic to disappear when the app isn't running. Paused until next week.
- 2026-12-10 (v1.2.0): replay report (two builders), Neural Engine research (no), voice gates (builder), Speaker
  gate default, phantom listener found and worked around, Raycast is not the culprit (it reads the Hollyland).
- 2026-12-10 (v1.1.2): per-mic training, red icon, diagnostics export; tested migration, filter on, red state on an
  untrained mic. Left: Caleb's real use, then the log review.
- 2026-12-10 (v1.1.1): forked, reviewed, built, installed driver and app on the MacBook Pro; reliability fixes; offline
  and end-to-end tests with synthetic voices. Left: Caleb's enrolment and Raycast test, replay bench, Mac mini.

## Open questions
- For Caleb: keep the mic open while the app runs (no start clipping, orange mic dot always on)? Default: no, as upstream.

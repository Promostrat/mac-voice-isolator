# Promostrat fork: changes from upstream

Upstream: https://github.com/ilirhushi/mac-voice-isolator (remote `upstream`, fetch-only).
Baseline: tag `baseline-upstream-v1.1.0` (upstream `18fa327`). Fork version lives in `VERSION`.
The driver is unchanged from upstream; every change below is in the app or the scripts.

## 1.3.0 (10 Dec 2026): mic hidden while the app is closed; better training; honest report

- **Voice Isolator Microphone only exists while the app runs** (Caleb's request; first change to the
  driver). The app pings the driver every second through a settable custom property on the plugin
  object (`'viHb'`, goodbye `'viBy'`); after 5 s without a ping (uptime clock, so sleep doesn't count)
  the driver removes the device, so apps fall back to their next mic. A goodbye only ages the last
  ping (1.5 s grace) so a second app copy quitting can't pull the mic from the running one. The
  listener count is cleared across removal. App Nap is off for the app so the ping keeps time.
  Driver tests: `Tests/heartbeat_policy_test.cpp`, `Tests/driver_heartbeat_test.cpp` (loads the built
  driver with a fake host). Live on the MacBook Pro: present while running, gone 3 s after quit and
  within 7 s of `kill -9`, back on relaunch, recording works after re-add, coreaudiod unaffected.
- **Mic meter:** target zone (−12 to −6 dBFS), 2 s peak hold, red "Clipped" for 3 s at ≥ −1 dBFS;
  session summary logs the peak and clipping.
- **Voice training:** 30 s with a longer script; the reference is the average of 1.5 s windows of
  speech; a quality score (good/fair/poor) after training and per mic in Settings; level advice
  (too quiet / clipped). The speaker threshold is personal: 10th percentile of his own windows
  minus 0.10, clamped to 0.35–0.45. Profiles are built off the processing thread; until ready, the
  panel says loudly that other voices aren't being removed.
- **Live readout** in the panel: voice match score, you / not you, gate open or closed.
- **Replay report:** warns at the top and gives no best setting when the voice match can't separate
  the speakers (over a third of stretches within ±0.10 of the threshold, or medians under 0.25
  apart, or only one group); always prints the threshold and training score. Dictation recorded
  while a report runs is kept.
- Meter timer runs only while audio runs: idle 0.0% CPU, 0 idle wake-ups (measured).

## 1.2.0 (10 Dec 2026): replay report and voice gates

- **Replay report** (Settings): collects the newest 2 minutes of raw dictation audio on disk
  (`.rc.dat`, owner-only); at 2:00 "Create replay report..." saves a folder with `report.md`
  (comparison of modes, advice, diagnostics) and `raw-audio.wav`. Spec: `replay-report-spec.md`.
  Optional Parakeet transcription via `scripts/fetch-replay-models.sh`.
- **Default isolation is the Speaker gate** (controller ruling, 10 Dec 2026, on the synthetic
  replay: 0 colleague words leaked vs 72, speech untouched, ~20% of a core while talking).
- **Phantom listener fix:** the driver's listener count could go stale and keep processing
  running for hours; the app now trusts macOS's list of processes reading the virtual mic
  (macOS 14+), logs disagreements, and re-checks 0.3 s and 1 s after each change.
- **Plain icon:** always the waveform circle, red when something needs attention.
- Menu panel height follows its content again (upstream's fix, lost when Settings moved).

- **"Only my voice" has four ways to work** (new setting "isolation", picked in the menu panel
  under the toggle, one plain caption each; default Speaker gate):
  Voice filter (VoxLock, as before) · Level gate · Speaker gate · Speaker gate + voice filter.
- **Voice gates** (`VoiceGate.swift`, one implementation used live and by the replay report):
  300 ms look-ahead so the gate is open before the first word, 400 ms hold after speech,
  10 ms fades. Level gate: 200 ms level within 6 dB of his trained speech level (the brief's
  12 dB let colleagues 15 dB quieter through on the bench) and the Silero speech detector.
  Speaker gate: speech detector plus a WeSpeaker voice match of the last 1 s every 250 ms,
  only while speech is heard; the first 0.5 s of fresh speech is let through if it's within
  12 dB of his level, then the first voice match corrects it. Speaker gate + voice filter runs
  VoxLock only while the gate is open, restarted fresh at each opening.
- Silero VAD and WeSpeaker ResNet34 now ship in the app (`fetch-deps.sh`, checked by
  `build.sh`); the replay report uses the bundled copies, Parakeet stays an optional download.
- **Launch race fixed:** the processing thread waits for a preload in flight instead of loading
  VoxLock a second time. Only the models the chosen mode needs are preloaded; his voice
  reference for the gates is computed once per training sample (~1 s) and kept.
- Replay report: configurations are now current settings, isolation off, Level gate, Speaker
  gate, Speaker gate + voice filter (and Voice filter if not current); the 80 ms and
  noise-toggled runs are gone. New columns: first words lost after a pause, gate open time,
  measured CPU per config.
- Session summary line includes the mode and, for gates, the share of time the gate was open.
- Measured on the synthetic bench (M1 Pro, busy Mac): in silence every gate mode costs about 1%
  of one core (the voice filter 300%); over a talking scene the level gate costs 1%, the speaker
  gate 20%, speaker gate + voice filter 170 to 180%, the voice filter 240 to 310%. All gate modes let
  0 of 168 colleague words through, where the voice filter let 72 through; every mode kept all 10
  sentence-opening words.

## 1.1.2 (10 Dec 2026)

- **Voice training per microphone** (Caleb's design). Each mic keeps its own recording; switching to
  a mic with no training is fine unless "Only my voice" is on, in which case the icon turns red and
  the panel says to train that mic. Falling back to another mic is no longer a warning on its own.
  Upstream's single sample is moved to the chosen mic on first launch.
- **Red icon instead of a hazard symbol:** the usual icon, drawn red, whenever something needs you.
  Warnings in the panel are red too.
- **Diagnostics in Settings:** Copy diagnostics, Save diagnostics... and Save full log... (Markdown):
  setup, current status, which mics are trained, and the log. The log is a local file
  (`~/Library/Application Support/VoiceIsolator/diagnostics.log`, owner-only, 2 MB then one rotation)
  so it survives restarts. Each dictation gets a one-line session summary (length, mic, first-audio
  delay, average and worst load, slow chunks, dropouts, filter state); 5-second lines only appear when
  something went wrong. Voice training logs its level and peak, to judge mic gain.
- The thread-priority raise is now known not to reach ONNX Runtime's workers (they aren't plain
  threads); kept only until the log review, then removed or replaced.

## 1.1.1 (10 Dec 2026)

- **Models stay loaded between uses** (`ModelCache` in `Processor.swift`). The app closes the real
  mic whenever nothing listens to the virtual mic, and upstream reloaded VoxLock (~0.9 s on an
  M1 Pro) on every reopen, clipping the start of each dictation. Models now load at launch and are
  kept for the life of the app (~165 MB of memory, no CPU while idle).
- **VoxLock uses up to 4 threads** (half the cores, capped at 4) at every latency setting. Upstream
  used 1 thread at 40 and 80 ms, which needs 140% of real time on an M1 Pro.
- **No more silent pass-through.** An orange warning line (and a warning menu bar icon) shows when
  "Only my voice" is on but not filtering (model or voice sample failed to load), when processing
  falls behind real time, and when the chosen mic is missing and another is being used. It clears
  itself when the problem goes away.
- **Local diagnostics:** every 5 s while audio runs, one line with load, dropouts and overflows goes
  to the macOS unified log (nothing leaves the Mac). Read it with
  `/usr/bin/log show --last 10m --predicate 'subsystem == "agency.prompt-digital.VoiceIsolator"'`
  (use the full path: zsh has its own `log` command).
- Voice sample file is written owner-only (`0600`).
- `fetch-deps.sh` refuses a libASPL checkout that isn't the pinned commit.
- `uninstall.sh` also resets the microphone permission and reminds you about Launch at login.
- Version shown in Settings; `build.sh` stamps it from `VERSION`.
- **Idle CPU 31% to 0.1%.** Upstream re-published meter values 15 times a second even when unchanged,
  and the menu bar item redrew each time. Values are now published only when they change, and the
  menu bar icon has its own small model.
- **Menu bar icon at the same size as other apps' icons** (16 pt, medium weight).
- **Models unload after 1 hour unused** and reload on next use (Caleb's choice).
- **40 ms more output cushion**, so short CPU spikes don't empty the virtual mic.
- **Worker-thread priority raise** (`vi_threads_boost_new`): raises ONNX Runtime's threads to the
  audio thread's priority band. Unverified: it found 0 threads in the latest runs.
- **Developer ID signing option:** `build.sh` signs with the certificate in `CODESIGN_IDENTITY` or a
  git-ignored `.signing-identity` file (ad-hoc otherwise), so macOS stops re-asking for the mic.
- More diagnostics: start, stop, listener count, model load time, status changes.

Measured end to end (recorder on the virtual mic, M1 Pro at load average 15 to 25): VoxLock at
62 to 67% of real time, 0 dropouts counted by the app over 3 × 18 s; first audio about 0.28 s after
the recording app opens the mic (0.075 s with VoxLock off).

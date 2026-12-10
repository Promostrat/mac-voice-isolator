# Promostrat fork: changes from upstream

Upstream: https://github.com/ilirhushi/mac-voice-isolator (remote `upstream`, fetch-only).
Baseline: tag `baseline-upstream-v1.1.0` (upstream `18fa327`). Fork version lives in `VERSION`.
The driver is unchanged from upstream; every change below is in the app or the scripts.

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

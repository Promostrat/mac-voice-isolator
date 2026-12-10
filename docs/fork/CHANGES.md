# Promostrat fork: changes from upstream

Upstream: https://github.com/ilirhushi/mac-voice-isolator (remote `upstream`, fetch-only).
Baseline: tag `baseline-upstream-v1.1.0` (upstream `18fa327`). Fork version lives in `VERSION`.
The driver is unchanged from upstream; every change below is in the app or the scripts.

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

## Known issue (open)

Under heavy load from other apps, VoxLock still drops audio: ONNX Runtime's worker threads run at
normal priority and busy-wait, so they queue behind other busy processes. See HANDOVER.md.

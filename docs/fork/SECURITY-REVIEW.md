# Security and technical review (Promostrat fork)

Reviewed 10 Dec 2026 against upstream `ilirhushi/mac-voice-isolator` at `18fa327` (v1.1.0, tagged
`baseline-upstream-v1.1.0` in this fork). Machine: MacBook Pro (M1 Pro), macOS 27.2.1, Xcode 27.2.

Scope: every line of the project's own code (app, driver, scripts, CI), the build outputs, and the
provenance of every downloaded dependency. Not in scope: auditing the third-party libraries' own
source (libASPL, sherpa-onnx, ONNX Runtime) or the model weights beyond provenance.

**Verdict: safe to install.** No network code, no hidden persistence, no privilege beyond the one
`sudo` step that copies the driver. Findings below are hardening and reliability items, none
blocking.

## What was checked and what was found

| Area | Finding | Risk |
|---|---|---|
| Build and fetch scripts | `fetch-deps.sh` downloads 3 archives over HTTPS and checks a pinned SHA-256 for each; aborts on mismatch. libASPL is `git clone --branch v3.1.2` (a tag, not a commit). | Low. Tags can be moved; fork pins the commit (`47f688ed`). |
| Dependency provenance | All three downloads match the SHA-256 digests GitHub itself computed for the official `k2-fsa/sherpa-onnx` release assets (models uploaded by its maintainer, runtime built by its CI). sherpa-onnx: ~16.5k stars. VoxLock: Apache-2.0, 144 stars, created Oct 2026. | Low. Trust root is the sherpa-onnx project, not the upstream author's hashes. |
| Install scripts | `install.sh`: `sudo` copies the driver to `/Library/Audio/Plug-Ins/HAL`, sets root ownership, restarts `coreaudiod` (sound drops for ~1 s). App copied to `/Applications` without sudo. Nothing else. | Low. |
| HAL driver | 246 lines of C++ on libASPL. Links only CoreFoundation, libc++, libSystem. No file, network or process calls. Loopback ring plus a custom property counting which apps listen. Runs inside macOS's sandboxed audio-driver host, not as a kernel extension. | Low. Unsynchronised ring read/write can at worst glitch a sample, not crash. |
| Entitlements and signing | Ad-hoc signed, no entitlements, no hardened runtime, not sandboxed, not notarised. Built locally so no quarantine flag is involved; only the release-zip installer strips quarantine. | Low for a locally built app. Side effect: macOS may re-ask for microphone access after each rebuild (ad-hoc signatures change). |
| Permissions | Microphone only (standard macOS prompt). No accessibility, screen recording, input monitoring, files or contacts. | Low. |
| Network | No socket, DNS, URL-session or CFNetwork imports in either binary. `dlopen` is present only through ONNX Runtime's plug-in loader; the app requests the plain CPU provider. Runtime check with `lsof -i` after install (see below). | None found. |
| Voice enrolment | 12 s of your voice stored as raw 48 kHz floats at `~/Library/Application Support/VoiceIsolator/voice-sample-48k.f32` (2.3 MB). Not encrypted; protected by `~/Library` being owner-only (`drwx------`). Never transmitted. Deleted by the in-app button and by `uninstall.sh`. | Low. It is a biometric-like sample, so it stays out of any sync or backup you don't control. |
| Persistence | Launch at login only if you tick it (`SMAppService`, visible in System Settings → Login Items). No launch agents, daemons or helpers. | None. |
| Uninstall | `uninstall.sh` removes app, driver, voice sample and settings. Misses the login-item registration and the microphone permission record. | Low. Fork adds both. |
| CI (GitHub Actions) | Builds on push; `release.yml` publishes a zip on a `v*` tag. Actions are off by default on forks. | None for local use. |

Runtime network check (after install): `lsof -i -a -p $(pgrep VoiceIsolator)` must print nothing
while audio is running.

## Reliability findings that affect your use case

Measured offline with a small bench harness (the app's own model wrapper, 40 ms chunks, synthetic voices
from macOS `say`), M1 Pro under normal working load.

1. **The default setting can't keep up on this Mac.** VoxLock at 40 ms with 1 thread (the app's
   default) needs 56 ms per 40 ms chunk: 140% of real time. Audio would back up, then be dropped.
   2 threads: 86%. 4 threads: 61%. 80 ms with 1 thread: 103%. Upstream only uses 2 threads at 20 ms.
2. **Start of dictation will be clipped.** Since v1.1.0 the app closes the real mic until an app
   listens to the virtual mic, and reloads the models every time it reopens. VoxLock takes about
   0.9 s to load, so the first second or so of each Raycast dictation is lost or delayed.
3. **Silent pass-through.** If your voice sample fails to load into the model, the app passes
   unfiltered audio with no warning. If the selected mic disconnects, it silently switches to
   another mic (usually the built-in one).
4. **Suppression quality depends on how different the voices are.** A female colleague voice was
   cut by 44 to 52 dB in pauses and while overlapping. A male voice of the same accent as "me" got
   through almost untouched, even alone. Synthetic voices exaggerate this; the real test is your
   voice against your colleagues'.
5. **Configuration trap:** Raycast is set to use the system default input. If you make Voice
   Isolator Microphone the system default, the app's "System default" source would fall back to the
   built-in mic, so the Hollyland must be picked explicitly in the app.

## Addendum: 1.3.0 driver change (10 Dec 2026)

The driver gained two settable custom properties on its plugin object (`'viHb'` ping, `'viBy'`
goodbye) and one ordinary worker thread that adds or removes the device. Any local process can set
them; the worst it can do is keep the virtual mic visible or hide it for a few seconds (no data,
no code path, values ignored). Nothing was added to the realtime audio path. An adversarial review
(ThreadSanitizer and a concurrent stress run against the built driver, lock order checked in libASPL
v3.1.2) found no Critical issues; its fixes are in. Still no file, network or process calls.

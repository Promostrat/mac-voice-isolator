# Replay report: spec (Promostrat fork, 10 Dec 2026)

Caleb's design, decided 10 Dec 2026. The app quietly keeps the most recent 2 minutes of raw dictation
audio. In Settings he sees how much has been collected; at 2:00 a button turns green. Clicking it
replays that audio through the app's own processing under a few settings and saves a Markdown report
(diagnostics included) plus the raw audio as a WAV, then resets the count.

## Decisions (Caleb, 10 Dec 2026)
- Raw audio is kept **on disk** (survives restarts), owner-only, under a non-obvious file name with a
  dummy extension. It contains colleagues' voices; it never leaves the Mac except when he saves a report.
- The report folder includes the raw 2 minutes as a WAV.
- Words that leak through are counted with **Parakeet v3** (open NVIDIA model, sherpa-onnx export), and
  **speaker recognition** labels which stretches are Caleb and which are others. His own Parakeet is
  MacWhisper's proprietary build and may not be used.
- One "Save diagnostics..." button (full log always); the separate "Save full log" goes.

## Hard rules
- The app never goes online. Replay models are fetched by `scripts/fetch-replay-models.sh` into
  `~/Library/Application Support/VoiceIsolator/ReplayModels/` (`silero_vad.onnx`, `speaker.onnx`,
  `parakeet/{encoder,decoder,joiner}.int8.onnx`, `parakeet/tokens.txt`).
- Missing models fail loudly: the report still runs the level measurements, and says at the top, in
  plain words, which parts were skipped and how to get them. Never a silent partial report.
- Nothing runs automatically: replay only on his click. Heavy work runs off the main thread with
  visible progress; the live dictation path is never slowed (if a dictation starts during a replay,
  the replay keeps going at utility priority; that's acceptable).
- No new third-party dependencies beyond the models; use the sherpa-onnx C API already linked
  (`App/Sources/CSherpaOnnx/include/sherpa-onnx-c-api.h`).
- Logs and report never contain device UIDs or serial numbers. Transcripts of colleagues may appear
  in the report (local file he controls).

## Part A: collection and Settings (files: Processor.swift, AppController.swift, VoiceIsolatorApp.swift, new RawCapture.swift)
- Tap: in `Processor.run()`, the raw block at 48 kHz (after the input resampler, before any
  processing, gain or capture) is appended to a per-session in-memory buffer capped at 120 s
  (keep the newest). Not while the enrolment window is recording (`captureTarget > 0`).
- At each session end (`AppController.stopAudio`), the session's raw audio is merged into the store on
  a background queue: `RawCapture` keeps the newest 120 s of 48 kHz mono as Int16 in
  `~/Library/Application Support/VoiceIsolator/.rc.dat` (owner-only, 0600), with a tiny header or a
  companion UserDefaults entry holding: mic UID, mic name, seconds collected since last report.
  If a session uses a different mic from the stored audio, the store starts over (log it).
- `uninstall.sh` already removes the folder; no change needed.
- Settings, new section "Replay report" above Diagnostics:
  - "Dictation audio collected: m:ss of 2:00 (mic name)" with a small progress bar.
  - Button "Create replay report..." disabled until 120 s, green (`.tint(.green)`) when ready.
  - While running: progress text from the engine and a Cancel button.
  - Caption: what it does, that it includes colleagues' voices, that models are optional
    (`scripts/fetch-replay-models.sh`) and which ones are missing (from
    `ReplayEngine.modelStatus()`).
  - On click: NSSavePanel for a folder name "Mac Voice Isolator replay report YYYY-MM-DD HHmm";
    create that folder; run the engine; write `report.md` = engine markdown + "\n\n---\n\n" +
    `diagnosticsReport(fullLog: true)`; write `raw-audio.wav` (48 kHz 16-bit mono). Then reset the
    collected count to 0 (audio file cleared). Log start/end/failure via `Diag`.
- Diagnostics section: one "Save diagnostics..." (full log) plus "Copy diagnostics" (last 400 lines).

## Part B: engine (new files only: ReplayEngine.swift, SherpaModels.swift)
Interface (Part A codes against exactly this):
```swift
struct ReplaySettings { var chunkMs: Int; var removeNoise: Bool; var onlyMyVoice: Bool; var outputGainDB: Float }
struct ReplayInput {
    var raw48k: [Float]            // mono, 48 kHz, newest 2 minutes
    var micName: String
    var voiceSample48k: [Float]?   // Caleb's training for that mic, if any
    var current: ReplaySettings
    var models: ModelFiles          // existing app models (DPDFNet, VoxLock)
}
enum ReplayEngine {
    struct ModelStatus { var transcription: Bool; var speechDetector: Bool; var speakerMatch: Bool }
    static func modelStatus() -> ModelStatus
    /// Blocking; call off the main thread. `progress(fraction, label)` may be called from any thread.
    /// Returns the report as Markdown. Checks `isCancelled()` between steps and chunks.
    static func run(_ input: ReplayInput, progress: @escaping (Double, String) -> Void,
                    isCancelled: @escaping () -> Bool) -> String?   // nil = cancelled
}
```
Steps:
1. **Speech segments:** Silero VAD (via `SherpaOnnxCreateVoiceActivityDetector`) on 16 kHz.
   Without the model, fall back to an energy detector and say so.
2. **Who is speaking:** for each segment ≥ 0.6 s, speaker embedding (`SherpaOnnxCreateSpeakerEmbeddingExtractor`,
   `speaker.onnx`) vs the embedding of his training sample; cosine similarity → "you" / "others"
   (threshold 0.45, tuned on the bench and reported with the distribution). Without the model or
   without a training sample, fall back to level: segments within 10 dB of the loudest decile are
   "you". Report which method was used.
3. **Configurations replayed** (each through the same `IsolationStage` and `VoiceGate` code as
   `Processor`, offline, one thread): (a) his current settings, (b) isolation off (baseline),
   (c) Level gate, (d) Speaker gate, (e) Speaker gate + voice filter, (f) Voice filter if it isn't
   the current mode. Skip duplicates. (Changed 10 Dec 2026: the 80 ms and noise-toggled runs took
   ~4 min each and differed little.) A CPU column comes from measured thread CPU time per config;
   first-word loss after a pause is a headline column.
   Measure model lag by cross-correlation and align output to input.
4. **Measurements per configuration:** for "others" segments, level in vs out (dB removed); for
   "you" segments, level change; first 300 ms and last 300 ms of each "you" segment (onset/tail
   change, worst case and median); percentage of time each config ran slower than real time.
5. **Words (Parakeet, offline recognizer, `nemo_transducer`):** transcribe the "others" segments in
   the raw input and in each config's output → leaked words = words recognised in output. Transcribe
   "you" segments raw vs current output → words lost (simple word-level edit distance).
6. **Advice** in plain words: input level (his speech peaks: below −24 dBFS "turn gain up", above
   −3 dBFS or clipping "turn gain down", else fine); gap between him and others (dB); best config
   and why; training quality (median similarity of his segments; below 0.55 suggests retraining in
   his normal position); whether the hardware noise cancelling or macOS mic mode is worth trying
   (only as "try it and run another report", never asserted).
7. Markdown: title, date, mic, 2-min length, a summary table (config × others removed dB ×
   leaked words × your onset/tail change × words lost × CPU), advice list, method notes (what was
   used and skipped), then transcripts in a `<details>` block.

Test without the app: compile the engine with `Denoisers.swift`, `Processor.swift` (for
`ModelFiles`/`ModelCache`) and the static libs, as the scratchpad bench does, and run it on a
synthetic scene (macOS `say` voices: one as "you" plus a quieter colleague). The report must show
the colleague removed in pauses, the "you" segments labelled correctly, and leaked words counted.

## Changes in 1.3.0 (10 Dec 2026)
- The speaker threshold is personal (`VoiceProfile.personalThreshold`: 10th percentile of his own
  training windows minus 0.10, clamped 0.35–0.45) instead of the fixed 0.45 above; the report prints it
  and the training quality score.
- Separability warning: when the voice match can't separate speakers, the report says so at the top,
  marks word columns unreliable and gives no best setting.
- A finished report removes only the audio it used; dictation recorded during the run is kept.

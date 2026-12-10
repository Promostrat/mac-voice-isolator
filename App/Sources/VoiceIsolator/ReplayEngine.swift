import Foundation

/// Replay report engine (Promostrat fork; spec: docs/fork/replay-report-spec.md, Part B).
/// Replays the newest 2 minutes of raw dictation audio through the app's own models under a
/// few settings, offline, and writes a Markdown report: how much of the colleagues' speech
/// each setting removes, what it does to Caleb's own speech, and which words leak through.
/// Nothing here runs unless Caleb clicks; nothing goes online. Missing optional models are
/// skipped loudly (a warning at the top of the report), never silently.

struct ReplaySettings {
    var chunkMs: Int
    var removeNoise: Bool
    var onlyMyVoice: Bool
    var isolation: IsolationMode
    var outputGainDB: Float
}

struct ReplayInput {
    var raw48k: [Float]            // mono, 48 kHz, newest 2 minutes
    var micName: String
    var voiceSample48k: [Float]?   // Caleb's training for that mic, if any
    var current: ReplaySettings
    var models: ModelFiles          // existing app models (DPDFNet, VoxLock)
}

enum ReplayEngine {
    struct ModelStatus {
        var transcription: Bool
        var speechDetector: Bool
        var speakerMatch: Bool

        /// Plain names of what's missing, for Settings and the report.
        var missing: [String] {
            var m: [String] = []
            if !speechDetector { m.append("speech detector (Silero VAD)") }
            if !speakerMatch { m.append("voice matcher (WeSpeaker)") }
            if !transcription { m.append("transcription (Parakeet v3)") }
            return m
        }
    }

    static func modelStatus() -> ModelStatus {
        ModelStatus(transcription: ReplayModels.hasParakeet,
                    speechDetector: ReplayModels.hasVAD,
                    speakerMatch: ReplayModels.hasSpeaker)
    }

    // The similarity at or above which a stretch counts as Caleb's is his personal threshold
    // from his training (`VoiceProfile.personalThreshold`), the same one the live gate uses.

    /// Below this median similarity for his own segments, the report suggests retraining.
    static let weakTrainingSimilarity: Float = 0.55

    /// When the voice match can't tell him from others, the per-setting numbers rest on
    /// wrong labels, so the report says so and gives no "best setting". Either rule fires:
    ///   - More than a third of the labelled stretches score within 0.10 of the threshold.
    ///     A stretch's score moves by about that much between tries on real audio (his live
    ///     stretches in the first real report spread 0.47 to 0.58), so these could fall
    ///     either side; with a third of them in doubt the leaked and lost word counts can
    ///     be off by that much.
    ///   - Both groups exist and their medians are less than 0.25 apart. On the clean
    ///     synthetic bench they were about 0.6 apart; the first real report had 0.19
    ///     (you 0.54, others 0.35), where one of his sentences was split between the two.
    static let borderlineBand: Float = 0.10
    static let borderlineShareLimit = 1.0 / 3
    static let minMedianGap: Float = 0.25

    struct Separability: Equatable {
        /// False when every labelled stretch went to one side (or none was labelled): then
        /// how well voices are told apart can't be judged at all.
        var judgeable: Bool = true
        /// Judgeable and passes both rules.
        var reliable: Bool
        var borderline: Int
        var labelled: Int
        var gap: Float?       // median(you) - median(others), when both exist
    }

    /// The rule above, on the similarities of the labelled stretches.
    static func separability(you: [Float], others: [Float], threshold: Float) -> Separability {
        let all = you + others
        let borderline = all.filter { abs($0 - threshold) < borderlineBand }.count
        let gap: Float? = you.isEmpty || others.isEmpty ? nil : median(you) - median(others)
        let tooMany = !all.isEmpty && Double(borderline) > Double(all.count) * borderlineShareLimit
        let tooClose = gap.map { $0 < minMedianGap } ?? false
        let judgeable = gap != nil
        return Separability(judgeable: judgeable, reliable: judgeable && !tooMany && !tooClose,
                            borderline: borderline, labelled: all.count, gap: gap)
    }

    static let rate = 48000
    static let asrRate = 16000

    /// Every model the replay loads runs with one thread, so all the work happens on the
    /// calling thread. ONNX Runtime's extra worker threads ignore the caller's priority and
    /// would compete with live dictation; one thread keeps the replay at the caller's QoS.
    static let modelThreads = 1

    /// Blocking: all work runs on the calling thread (models use `modelThreads` = 1). The app
    /// calls it from a `.background`-QoS queue so it never slows live dictation.
    /// `progress(fraction, label)` is called on the calling thread.
    /// Returns the report as Markdown. Checks `isCancelled()` between steps and chunks.
    static func run(_ input: ReplayInput, progress: @escaping (Double, String) -> Void,
                    isCancelled: @escaping () -> Bool) -> String? {
        var job = Job(input: input, progress: progress, isCancelled: isCancelled)
        return job.run()
    }
}

// MARK: - The job

private enum Who: String {
    case you = "you"
    case others = "others"
    case unlabelled = "too short"
}

/// One stretch of speech that gets a label. Long detector segments are cut into pieces of
/// at most 3 s so a colleague who answers without a pause still gets a label of their own.
private struct Segment {
    var range: Range<Int>        // 48 kHz samples of the raw input
    var who: Who = .unlabelled
    var similarity: Float?
    var startsSpeech: Bool       // first piece of a detector segment (an onset)
    var endsSpeech: Bool         // last piece (a tail)
    var seconds: Double { Double(range.count) / Double(ReplayEngine.rate) }
}

private struct Config {
    var name: String
    var settings: ReplaySettings
}

/// One configuration replayed: the output aligned to the input, plus what was measured.
private struct ConfigResult {
    var config: Config
    var voiceFilterRan: Bool
    var problem: String?
    var aligned: [Float] = []    // 48 kHz, same length and timing as the input
    var lagMs: Double?
    var chunks = 0
    var p95Load = 0.0
    var medianLoad = 0.0
    /// Measured CPU time of this config's processing (thread CPU, everything on one thread)
    /// over the audio's length: 1.0 = one full core.
    var cpuShare = 0.0
    /// Gate modes: share of the time the gate was open; how often VoxLock restarted.
    var gateOpen: Double?
    var voiceRestarts: Int?
    // Measurements (dB, output gain taken out).
    var othersRemovedDB: Float?          // all others stretches together (loud ones dominate)
    var othersRemovedMedianDB: Float?    // the typical stretch
    var othersStretchesRemoved = 0       // stretches cut by 20 dB or more
    var youChangeDB: Float?
    var onsetMedianDB: Float?
    var onsetWorstDB: Float?
    var tailMedianDB: Float?
    var tailWorstDB: Float?
    // Words.
    var words: [[Transcriber.Word]] = []   // per segment, in output
    var leakedWords: Int?
    var lostWords: Int?
    /// First word of his speech after each pause: how many went missing in the output.
    var firstWordsLost: Int?
}

private struct Job {
    let input: ReplayInput
    let progress: (Double, String) -> Void
    let isCancelled: () -> Bool

    var warnings: [String] = []     // loud, at the top
    var notes: [String] = []        // method notes
    var segments: [Segment] = []
    var speechRanges: [Range<Int>] = []   // detector segments, 48 kHz
    var labelMethod = ""
    var raw16: [Float] = []
    var rawWords: [[Transcriber.Word]] = []
    var results: [ConfigResult] = []
    var asrDone = false
    var firstWordsCounted = 0   // his onsets with a first word recognised in the original
    /// His voice profile for this mic (reference, quality, personal threshold), when built.
    var profile: VoiceProfile?
    var profileProblem: String?
    /// Set when labels came from the voice match; nil otherwise.
    var separability: ReplayEngine.Separability?
    /// The two groups exist but overlap: strong warning, word columns marked.
    var labelsUnreliable: Bool { separability.map { $0.judgeable && !$0.reliable } ?? false }
    /// Only one group (or none): separation can't be judged; a softer note.
    var labelsUnjudgeable: Bool { separability.map { !$0.judgeable } ?? false }
    /// No "best setting" when the labels are unreliable or can't be judged.
    var noAdvice: Bool { labelsUnreliable || labelsUnjudgeable }
    var timings: [(String, Double)] = []

    init(input: ReplayInput, progress: @escaping (Double, String) -> Void, isCancelled: @escaping () -> Bool) {
        self.input = input
        self.progress = progress
        self.isCancelled = isCancelled
    }

    var rate: Int { ReplayEngine.rate }

    mutating func run() -> String? {
        let started = Date()
        guard input.raw48k.count >= rate * 5 else {
            return header() + "\n> **No report:** less than 5 seconds of audio was collected.\n"
        }
        let status = ReplayEngine.modelStatus()
        if !status.missing.isEmpty {
            warnings.append("Missing models: \(status.missing.joined(separator: ", ")). Those parts were skipped or replaced by simpler level-based methods (see Method notes). To get them, run `scripts/fetch-replay-models.sh` in the app's source folder, then create another report.")
        }

        // 1. Speech segments.
        progress(0.01, "Finding speech")
        var t = Date()
        raw16 = Self.downsample(input.raw48k, to: ReplayEngine.asrRate)
        guard findSpeech(status: status) else { return nil }
        timings.append(("Speech detection", Date().timeIntervalSince(t)))
        if isCancelled() { return nil }

        // 2. Who is speaking.
        progress(0.06, "Recognising voices")
        t = Date()
        guard labelSpeakers(status: status) else { return nil }
        timings.append(("Voice matching", Date().timeIntervalSince(t)))
        if isCancelled() { return nil }

        // 3 and 4. Replay each configuration and measure it.
        let configs = configurations()
        for (i, config) in configs.enumerated() {
            let lo = 0.12 + 0.5 * Double(i) / Double(configs.count)
            let span = 0.5 / Double(configs.count)
            t = Date()
            guard var r = replay(config, report: { f in
                progress(lo + span * f, "Replaying \(i + 1) of \(configs.count): \(config.name)")
            }) else { return nil }
            measure(&r)
            results.append(r)
            timings.append(("Replay \(config.name)", Date().timeIntervalSince(t)))
        }

        // 5. Words.
        if status.transcription {
            t = Date()
            guard transcribeAll() else { return nil }
            timings.append(("Transcription", Date().timeIntervalSince(t)))
        } else {
            notes.append("Words were not counted: the transcription model (Parakeet v3) is missing.")
        }

        progress(1, "Writing report")
        timings.append(("Total", Date().timeIntervalSince(started)))
        return markdown()
    }

    // MARK: Step 1: speech segments

    mutating func findSpeech(status: ReplayEngine.ModelStatus) -> Bool {
        var found16: [Range<Int>]?
        if status.speechDetector {
            if let vad = SpeechDetector(model: ReplayModels.vad) {
                guard let s = vad.segments(raw16, isCancelled: isCancelled) else { return false }
                found16 = s
                notes.append("Speech found with the Silero speech detector.")
            } else {
                Diag.error("replay: speech detector model failed to load")
                warnings.append("The speech detector model is present but failed to load, so a simple level detector was used instead. Re-run `scripts/fetch-replay-models.sh`.")
            }
        }
        if found16 == nil {
            found16 = Self.energySegments(raw16, rate: ReplayEngine.asrRate)
            notes.append("Speech found with a simple level detector (the Silero speech detector was not available), so quiet speech and pauses are less precise.")
        }
        let ratio = rate / ReplayEngine.asrRate
        speechRanges = (found16 ?? []).map { ($0.lowerBound * ratio)..<min(input.raw48k.count, $0.upperBound * ratio) }

        // Cut long segments into pieces of at most 3 s (each at least 1.5 s).
        let maxPiece = rate * 3
        for r in speechRanges {
            let pieces = max(1, Int((Double(r.count) / Double(maxPiece)).rounded(.up)))
            let size = r.count / pieces
            for p in 0..<pieces {
                let lo = r.lowerBound + p * size
                let hi = p == pieces - 1 ? r.upperBound : lo + size
                segments.append(Segment(range: lo..<hi, startsSpeech: p == 0, endsSpeech: p == pieces - 1))
            }
        }
        return true
    }

    /// Fallback speech detector: 30 ms frames more than 12 dB above the noise floor
    /// (10th percentile frame), gaps under 0.3 s bridged, stretches under 0.25 s dropped.
    static func energySegments(_ x: [Float], rate: Int) -> [Range<Int>] {
        let frame = rate * 30 / 1000
        guard x.count >= frame * 10 else { return [] }
        var levels: [Float] = []
        var i = 0
        while i + frame <= x.count {
            levels.append(dB(rms(x[i..<i + frame])))
            i += frame
        }
        let floor = levels.sorted()[levels.count / 10]
        let threshold = max(floor + 12, -60)
        var out: [Range<Int>] = []
        var start: Int?
        var lastSpeech = -1
        let bridge = Int(0.3 * Double(rate) / Double(frame))
        for (f, level) in levels.enumerated() {
            if level >= threshold {
                if start == nil { start = f }
                else if f - lastSpeech > bridge, let s = start {
                    out.append(s * frame..<(lastSpeech + 1) * frame)
                    start = f
                }
                lastSpeech = f
            }
        }
        if let s = start { out.append(s * frame..<(lastSpeech + 1) * frame) }
        return out.filter { $0.count >= rate / 4 }
    }

    // MARK: Step 2: who is speaking

    mutating func labelSpeakers(status: ReplayEngine.ModelStatus) -> Bool {
        let minSamples = Int(0.6 * Double(rate))
        let ratio = rate / ReplayEngine.asrRate
        var embedder: SpeakerEmbedder?
        if status.speakerMatch {
            embedder = SpeakerEmbedder(model: ReplayModels.speaker, threads: ReplayEngine.modelThreads)
            if embedder == nil {
                Diag.error("replay: voice matcher model failed to load")
                warnings.append("The voice matcher model is present but failed to load, so voices were told apart by loudness instead. Re-run `scripts/fetch-replay-models.sh`.")
            }
        }
        if let embedder {
            if let sample = input.voiceSample48k, !sample.isEmpty {
                switch VoiceProfileStore.loadOrBuild(sample: sample, embedder: embedder,
                                                     vadModel: status.speechDetector ? ReplayModels.vad : nil) {
                case let .success(p):
                    profile = p
                case let .failure(f):
                    profileProblem = f.message
                    warnings.append("Your voice training for this mic couldn't be used for voice matching: \(f.message) Voices were told apart by loudness instead.")
                }
            } else {
                warnings.append("There is no voice training for this mic, so voices were told apart by loudness instead, and the voice filter could not run. Train your voice in Settings, then create another report.")
            }
        }

        if let embedder, let profile {
            let reference = profile.embedding
            labelMethod = "voice match"
            for i in segments.indices where segments[i].range.count >= minSamples {
                if i % 4 == 0, isCancelled() { return false }
                progress(0.06 + 0.06 * Double(i) / Double(max(1, segments.count)), "Recognising voices")
                let r = segments[i].range
                let lo = r.lowerBound / ratio, hi = min(raw16.count, r.upperBound / ratio)
                guard let e = embedder.embedding(raw16[lo..<hi]) else { continue }
                let sim = SpeakerEmbedder.cosine(e, reference)
                segments[i].similarity = sim
                segments[i].who = sim >= profile.threshold ? .you : .others
            }
            notes.append(String(format: "Voices told apart by voice match (WeSpeaker embeddings, cosine similarity to your voice reference; %.2f or more = you, your personal threshold). Your reference is the average of %d overlapping 1.5 s windows of your training's speech; the threshold is the 10th percentile of your own 1 s training windows (each matched against the windows that don't overlap it) minus %.2f, kept between %.2f and %.2f. Stretches shorter than 0.6 s are not labelled.", profile.threshold, profile.referenceWindows, VoiceProfile.thresholdMargin, VoiceProfile.thresholdFloor, VoiceProfile.thresholdCeiling))
            let sep = ReplayEngine.separability(you: segments.filter { $0.who == .you }.compactMap(\.similarity),
                                                others: segments.filter { $0.who == .others }.compactMap(\.similarity),
                                                threshold: profile.threshold)
            separability = sep
            notes.append(String(format: "Telling you apart: %d of %d labelled stretches scored within %.2f of the threshold%@. The labels count as unreliable when more than a third are that close, or when the two medians are less than %.2f apart.", sep.borderline, sep.labelled, ReplayEngine.borderlineBand, sep.gap.map { String(format: "; your median is %.2f above others'", $0) } ?? "", ReplayEngine.minMedianGap))
        } else {
            labelMethod = "loudness"
            // Without a voice match: Caleb is nearest the mic, so stretches within 10 dB
            // of the loudest tenth are taken to be him.
            let levels = segments.map { dB(rms(input.raw48k[$0.range])) }
            let sorted = levels.sorted()
            let loud = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
            for i in segments.indices where segments[i].range.count >= minSamples {
                segments[i].who = levels[i] >= loud - 10 ? .you : .others
            }
            notes.append("Voices told apart by loudness only (stretches within 10 dB of the loudest tenth count as you). This is a rough guess: a loud colleague counts as you and quiet speech of yours counts as others.")
        }
        return true
    }

    // MARK: Step 3: configurations

    /// Current settings; isolation off (baseline); each gate; and the voice filter if it isn't
    /// already the current mode. All at his chunk size, noise setting and gain; duplicates
    /// skipped. "Only my voice" only counts as on when there's a training sample, as in the app.
    func configurations() -> [Config] {
        let hasSample = !(input.voiceSample48k ?? []).isEmpty
        var current = input.current
        if !hasSample { current.onlyMyVoice = false }
        var list: [Config] = [Config(name: "Your settings", settings: current)]
        var off = current; off.onlyMyVoice = false
        list.append(Config(name: "Isolation off", settings: off))
        if hasSample {
            for mode in [IsolationMode.levelGate, .speakerGate, .speakerGateVoiceFilter, .voiceFilter] {
                var c = current
                c.onlyMyVoice = true
                c.isolation = mode
                list.append(Config(name: mode.title, settings: c))
            }
        }
        var seen: [ReplaySettings] = []
        return list.filter { cfg in
            if seen.contains(where: { $0.same(as: cfg.settings) }) { return false }
            seen.append(cfg.settings)
            return true
        }
    }

    /// Runs one configuration exactly like `Processor`: 48 kHz chunks -> [DPDFNet] ->
    /// ["Only my voice" through the same IsolationStage and VoiceGate code] -> output gain.
    /// Then measures the delay and aligns. Every model runs with one thread on this thread,
    /// so the thread's CPU time is the configuration's whole cost.
    func replay(_ config: Config, report: (Double) -> Void) -> ConfigResult? {
        let s = config.settings
        var result = ConfigResult(config: config, voiceFilterRan: false)
        let models = input.models
        var noise: StreamingDenoiser?
        var stage: IsolationStage?
        if s.removeNoise {
            // One thread: StreamingDenoiser's default, as in the app.
            noise = StreamingDenoiser.noiseSuppressor(model: models.noise)
            if noise == nil {
                Diag.error("replay: noise model failed to load")
                result.problem = "the noise model failed to load, so noise was not removed"
            }
        }
        if s.onlyMyVoice, let sample = input.voiceSample48k {
            let mode = s.isolation
            var voice: StreamingDenoiser?
            if mode.usesVoiceFilter {
                voice = StreamingDenoiser.voiceIsolator(
                    enrollModel: models.voxEnroll, chunkModel: models.voxChunk, threads: ReplayEngine.modelThreads)
                if let v = voice, v.setVoiceSample(sample, sampleRate: rate) {
                    result.voiceFilterRan = true
                } else {
                    Diag.error("replay: voice filter could not start")
                    result.problem = "the voice filter could not start (model or training failed to load), so other voices were not removed"
                    voice = nil
                }
            }
            var gate: VoiceGate?
            if let kind = mode.gateKind, result.problem == nil {
                let detector = ReplayModels.hasVAD ? LiveSpeechDetector(model: ReplayModels.vad) : nil
                let embedder = kind == .speaker && ReplayModels.hasSpeaker
                    ? SpeakerEmbedder(model: ReplayModels.speaker, threads: ReplayEngine.modelThreads) : nil
                // Off the live path, so it may build the profile (normally already cached by
                // the labelling step).
                let profile: (() -> Result<VoiceProfile, VoiceProfile.Failure>)? = embedder.map { e in
                    { VoiceProfileStore.loadOrBuild(sample: sample, embedder: e, vadModel: ReplayModels.hasVAD ? ReplayModels.vad : nil) }
                }
                if case let .success(ref) = VoiceGate.reference(sample48k: sample, voiceProfile: profile) {
                    gate = VoiceGate(kind: kind, reference: ref, detector: detector, embedder: embedder)
                }
                if gate == nil {
                    Diag.error("replay: voice gate could not start")
                    result.problem = kind == .speaker && (detector == nil || embedder == nil)
                        ? "the speech models are missing or failed to load, so the speaker gate could not run"
                        : "the voice gate could not start (training unusable), so other voices were not removed"
                } else if detector == nil {
                    result.problem = "the speech detector is missing, so the level gate ran on level alone (loud noises also open it)"
                }
            }
            stage = IsolationStage(mode: mode, gate: gate, voice: voice)
            if stage == nil, result.problem == nil {
                result.problem = "\"Only my voice\" could not start, so other voices were not removed"
            }
        }

        // Half a second of silence after the end flushes what the models still hold, plus
        // the gate's look-ahead (it hands out audio that much later).
        let tailPad = rate / 2 + (stage?.gate != nil ? rate * VoiceGate.lookAheadMs / 1000 : 0)
        let padded = input.raw48k + [Float](repeating: 0, count: tailPad)
        let chunk = s.chunkMs * rate / 1000
        let chunkSeconds = Double(chunk) / Double(rate)
        var out: [Float] = []
        out.reserveCapacity(padded.count + rate)
        var loads: [Double] = []
        var cpuNanos: UInt64 = 0
        let gain = powf(10, s.outputGainDB / 20)
        var i = 0
        while i + chunk <= padded.count {
            if loads.count % 25 == 0 {
                if isCancelled() { return nil }
                report(Double(i) / Double(padded.count))
            }
            let started = DispatchTime.now().uptimeNanoseconds
            let cpuStarted = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var block = Array(padded[i..<i + chunk])
            if let noise { block = noise.process(block, sampleRate: rate) }
            if let stage, !block.isEmpty { block = stage.process(block) }
            if s.outputGainDB != 0 {
                for k in block.indices { block[k] = max(-1, min(1, block[k] * gain)) }
            }
            out.append(contentsOf: block)
            cpuNanos += clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStarted
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
            loads.append(elapsed / chunkSeconds)
            i += chunk
        }
        result.chunks = loads.count
        let sortedLoads = loads.sorted()
        result.medianLoad = sortedLoads[sortedLoads.count / 2]
        result.p95Load = sortedLoads[min(sortedLoads.count - 1, sortedLoads.count * 95 / 100)]
        result.cpuShare = Double(cpuNanos) / 1e9 / (Double(loads.count) * chunkSeconds)
        if let g = stage?.gate { result.gateOpen = g.openFraction }
        if s.isolation == .speakerGateVoiceFilter, let stage { result.voiceRestarts = stage.voiceRestarts }

        // Align: the lag that best matches output to input over Caleb's speech (or any speech).
        let you = segments.filter { $0.who == .you }.map(\.range)
        let lag = Self.bestLag(input: input.raw48k, output: out, over: you.isEmpty ? speechRanges : you, rate: rate)
        result.lagMs = lag.map { Double($0) * 1000 / Double(rate) }
        let shift = lag ?? 0
        var aligned = [Float](repeating: 0, count: input.raw48k.count)
        for k in aligned.indices {
            let j = k + shift
            if j >= 0, j < out.count { aligned[k] = out[j] }
        }
        result.aligned = aligned
        return result
    }

    /// Lag (output minus input, in samples) with the highest cross-correlation, searched from
    /// -100 ms to +800 ms (the gates add 300 ms of look-ahead) on up to 10 s of speech. nil
    /// when the output has nothing to match.
    static func bestLag(input: [Float], output: [Float], over ranges: [Range<Int>], rate: Int) -> Int? {
        var idx: [Int] = []
        let limit = rate * 10
        for r in ranges {
            for k in stride(from: r.lowerBound, to: r.upperBound, by: 4) {
                idx.append(k)
                if idx.count * 4 >= limit { break }
            }
            if idx.count * 4 >= limit { break }
        }
        guard !idx.isEmpty else { return nil }
        var best: Float = 0
        var bestLag: Int?
        let step = rate / 2000 // 0.5 ms
        for lag in stride(from: -rate / 10, through: rate * 8 / 10, by: step) {
            var c: Float = 0
            for k in idx {
                let j = k + lag
                if j >= 0, j < output.count { c += input[k] * output[j] }
            }
            if c > best { best = c; bestLag = lag }
        }
        return bestLag
    }

    // MARK: Step 4: measurements

    func measure(_ r: inout ConfigResult) {
        let raw = input.raw48k
        let out = r.aligned
        let you = segments.filter { $0.who == .you }
        let others = segments.filter { $0.who == .others }
        let g = r.config.settings.outputGainDB
        if !others.isEmpty {
            r.othersRemovedDB = Self.level(raw, others.map(\.range)) - Self.level(out, others.map(\.range)) + g
            // Per stretch too: one colleague the filter can't tell apart dominates the total
            // and would hide that another colleague is removed completely.
            let each = others.map { Self.level(raw, [$0.range]) - Self.level(out, [$0.range]) + g }
            r.othersRemovedMedianDB = median(each)
            r.othersStretchesRemoved = each.filter { $0 >= 20 }.count
        }
        if !you.isEmpty {
            r.youChangeDB = Self.level(out, you.map(\.range)) - Self.level(raw, you.map(\.range)) - g
        }
        let edge = Int(0.3 * Double(rate))
        var onsets: [Float] = [], tails: [Float] = []
        for s in you where s.range.count >= edge * 2 {
            if s.startsSpeech {
                let head = s.range.lowerBound..<s.range.lowerBound + edge
                onsets.append(Self.level(out, [head]) - Self.level(raw, [head]) - g)
            }
            if s.endsSpeech {
                let tail = s.range.upperBound - edge..<s.range.upperBound
                tails.append(Self.level(out, [tail]) - Self.level(raw, [tail]) - g)
            }
        }
        if !onsets.isEmpty {
            r.onsetMedianDB = median(onsets)
            r.onsetWorstDB = onsets.min()
        }
        if !tails.isEmpty {
            r.tailMedianDB = median(tails)
            r.tailWorstDB = tails.min()
        }
    }

    // MARK: Step 5: words

    /// Transcribes the raw input and every configuration's aligned output in windows of up
    /// to 25 s of speech, so quiet leftovers are heard in context as a dictation app hears
    /// them. Each word is then credited to the labelled segment it starts in.
    mutating func transcribeAll() -> Bool {
        progress(0.62, "Loading transcription model")
        guard let asr = Transcriber(threads: ReplayEngine.modelThreads) else {
            Diag.error("replay: transcription model failed to load")
            warnings.append("The transcription model is present but failed to load, so words were not counted. Re-run `scripts/fetch-replay-models.sh`.")
            return true
        }
        let windows = Self.windows(speech: speechRanges, total: input.raw48k.count, rate: rate)
        let passes = 1 + results.count
        for pass in 0..<passes {
            if isCancelled() { return false }
            let label = pass == 0 ? "the original audio" : results[pass - 1].config.name
            let signal16 = pass == 0 ? raw16 : Self.downsample(results[pass - 1].aligned, to: ReplayEngine.asrRate)
            var perSegment = [[Transcriber.Word]](repeating: [], count: segments.count)
            for (w, window) in windows.enumerated() {
                if isCancelled() { return false }
                progress(0.65 + 0.35 * (Double(pass) + Double(w) / Double(windows.count)) / Double(passes),
                         "Transcribing \(pass + 1) of \(passes): \(label)")
                let lo = window.lowerBound / 3, hi = min(signal16.count, window.upperBound / 3)
                guard hi > lo else { continue }
                for word in asr.words(signal16[lo..<hi]) {
                    let at = window.lowerBound + Int(word.time * Double(rate))
                    if let s = segmentIndex(at: at) { perSegment[s].append(word) }
                }
            }
            if pass == 0 { rawWords = perSegment } else { results[pass - 1].words = perSegment }
        }
        let youIdx = segments.indices.filter { segments[$0].who == .you }
        let othersIdx = segments.indices.filter { segments[$0].who == .others }
        let rawYou = youIdx.flatMap { rawWords[$0] }.map { Self.normalise($0.text) }.filter { !$0.isEmpty }
        for i in results.indices {
            results[i].leakedWords = othersIdx.reduce(0) { n, s in
                n + results[i].words[s].filter { !Self.normalise($0.text).isEmpty }.count
            }
            let outYou = youIdx.flatMap { results[i].words[$0] }.map { Self.normalise($0.text) }.filter { !$0.isEmpty }
            results[i].lostWords = Self.editDistance(rawYou, outYou)
        }
        // First word after each pause, measured directly: each stretch of his speech that
        // starts after a pause is transcribed on its own (from 0.15 s before it), in the
        // original and in each output; the original's first word must be among the output's
        // first two. (Crediting words from the long windows above misplaced first words that
        // follow long silence, so it overstated the loss.)
        let onsets = youIdx.filter { segments[$0].startsSpeech }
        func firstWords(_ x: [Float], _ r: Range<Int>) -> [String] {
            let lo = max(0, r.lowerBound - rate * 15 / 100)
            let x16 = Self.downsample(Array(x[lo..<min(x.count, r.upperBound)]), to: ReplayEngine.asrRate)
            return asr.words(x16[...]).map { Self.normalise($0.text) }.filter { !$0.isEmpty }
        }
        var firsts: [(Int, String)] = []
        for s in onsets {
            if isCancelled() { return false }
            if let w = firstWords(input.raw48k, segments[s].range).first { firsts.append((s, w)) }
        }
        firstWordsCounted = firsts.count
        for i in results.indices {
            if isCancelled() { return false }
            results[i].firstWordsLost = firsts.filter { s, w in
                !firstWords(results[i].aligned, segments[s].range).prefix(2).contains(w)
            }.count
        }
        asrDone = true
        notes.append("Words counted with Parakeet v3 (offline). Leaked words = words recognised in the output during stretches labelled as others. Words lost = word-level differences (missing, changed or extra) between your stretches in the original audio and in the output. First words lost = stretches of your speech after a pause whose first word (each stretch transcribed on its own, from 0.15 s before it) is not among the first two words recognised in the output.")
        return true
    }

    /// Which labelled segment (you or others) a word starting at `at` belongs to, allowing
    /// 0.2 s of slack because word timings are approximate.
    func segmentIndex(at: Int) -> Int? {
        let slack = rate / 5
        var best: (Int, Int)?
        for (i, s) in segments.enumerated() where s.who != .unlabelled {
            let d = at < s.range.lowerBound ? s.range.lowerBound - at : (at >= s.range.upperBound ? at - s.range.upperBound + 1 : 0)
            if d <= slack, best == nil || d < best!.1 { best = (i, d) }
        }
        return best?.0
    }

    /// Windows (48 kHz samples) that each hold whole speech segments and at most 25 s of
    /// audio, with 0.3 s of context either side where there is room.
    static func windows(speech: [Range<Int>], total: Int, rate: Int) -> [Range<Int>] {
        let pad = rate * 3 / 10
        let maxLen = rate * 25
        var out: [Range<Int>] = []
        var current: Range<Int>?
        for s in speech {
            let lo = max(0, s.lowerBound - pad), hi = min(total, s.upperBound + pad)
            if let c = current, hi - c.lowerBound <= maxLen {
                current = c.lowerBound..<max(c.upperBound, hi)
            } else {
                if let c = current { out.append(c) }
                current = lo..<hi
            }
        }
        if let c = current { out.append(c) }
        // Neighbouring windows may overlap by their padding; trim so no word is counted twice.
        for i in out.indices.dropFirst() where out[i].lowerBound < out[i - 1].upperBound {
            let mid = (out[i].lowerBound + out[i - 1].upperBound) / 2
            out[i - 1] = out[i - 1].lowerBound..<mid
            out[i] = mid..<out[i].upperBound
        }
        return out
    }

    static func normalise(_ word: String) -> String {
        String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" })
    }

    /// Word-level Levenshtein distance.
    static func editDistance(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    // MARK: Signal helpers

    /// Whole-signal resample through the app's own `StreamResampler`, padded so the
    /// converter's last samples come out, then trimmed to the exact expected length.
    static func downsample(_ x: [Float], to target: Int) -> [Float] {
        guard let rs = StreamResampler(from: Double(ReplayEngine.rate), to: Double(target)) else { return [] }
        let want = x.count * target / ReplayEngine.rate
        var out: [Float] = []
        out.reserveCapacity(want + target)
        var i = 0
        let block = ReplayEngine.rate
        while i < x.count {
            out.append(contentsOf: rs.process(Array(x[i..<min(x.count, i + block)])))
            i += block
        }
        out.append(contentsOf: rs.process([Float](repeating: 0, count: ReplayEngine.rate / 10)))
        if out.count < want { out += [Float](repeating: 0, count: want - out.count) }
        return Array(out.prefix(want))
    }

    /// Level of the combined ranges, in dBFS (energy-weighted, so loud stretches dominate).
    static func level(_ x: [Float], _ ranges: [Range<Int>]) -> Float {
        var sum: Double = 0
        var n = 0
        for r in ranges {
            let hi = min(r.upperBound, x.count)
            guard r.lowerBound < hi else { continue }
            for k in r.lowerBound..<hi { sum += Double(x[k] * x[k]) }
            n += hi - r.lowerBound
        }
        return n == 0 ? -120 : dB(Float((sum / Double(n)).squareRoot()))
    }

    // MARK: Step 6 and 7: advice and Markdown

    func header() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d MMM yyyy, HH:mm"
        let seconds = Double(input.raw48k.count) / Double(rate)
        return """
        # Mac Voice Isolator replay report

        - **Date:** \(f.string(from: Date()))
        - **Mic:** \(input.micName)
        - **Audio replayed:** \(Self.clock(seconds)) of your most recent dictation
        - **Your settings:** \(Self.describe(input.current)), output gain \(Self.signed(input.current.outputGainDB)) dB, voice training for this mic: \((input.voiceSample48k ?? []).isEmpty ? "none" : "yes")
        \(voiceMatchLine())
        """
    }

    /// The threshold used and the training quality score, always printed.
    func voiceMatchLine() -> String {
        if let p = profile {
            return String(format: "- **Voice match:** counts as you from %.2f (your personal threshold, from your training). Your training recognises you: %@ (median %.2f, lowest tenth %.2f, over %d checks of %.0f s of speech)%@.%@\n",
                          p.threshold, p.quality.rawValue, p.matchMedian, p.matchLow, p.checkWindows, p.speechSeconds,
                          p.quality == .poor ? ", retrain recommended" : "",
                          p.levelAdvice.map { " Training level: " + $0 } ?? "")
        }
        if let problem = profileProblem {
            return "- **Voice match:** not used: \(problem)\n"
        }
        return "- **Voice match:** not used (\((input.voiceSample48k ?? []).isEmpty ? "no voice training for this mic" : "the voice matcher model is missing")).\n"
    }

    func markdown() -> String {
        var md = header()
        if labelsUnjudgeable, let sep = separability {
            md += sep.labelled == 0
                ? "\n> **Note: no stretch of speech was long enough to tell who was speaking, so the app can't judge how well it tells your voice from others here.** No setting is recommended from this recording.\n"
                : "\n> **Note: every labelled stretch was taken to be \(segments.contains { $0.who == .you } ? "you" : "others"), so the app can't judge how well it tells your voice from others here.** The measurements below still stand, but no setting is recommended from this recording. A recording with both you and colleagues talking gives a fuller report.\n"
        }
        if labelsUnreliable {
            md += "\n> **Warning: the app couldn't reliably tell your voice from others in this recording, so the per-setting numbers below may be wrong.** No setting is recommended from it. Columns marked \"unreliable\" depend directly on which stretches are yours. This happens when the voice training is weak or quiet, or when people talk over each other. If your training below is rated fair or poor, or too quiet, retrain it (Settings, with the mic gain set so your speech peaks in the marked zone on the meter), then create another report.\n"
        }
        if !warnings.isEmpty {
            md += "\n> **Warning: parts of this report were skipped or simplified.**\n"
            for w in warnings { md += "> - \(w)\n" }
        }

        let you = segments.filter { $0.who == .you }
        let others = segments.filter { $0.who == .others }
        md += "\n## Summary\n\n"
        md += "Speech found: \(Self.clock(you.reduce(0) { $0 + $1.seconds })) of you in \(you.count) stretches, \(Self.clock(others.reduce(0) { $0 + $1.seconds })) of others in \(others.count) stretches (told apart by \(labelMethod)).\n\n"
        let rawOthersWords = asrDone ? segments.indices.filter { segments[$0].who == .others }.reduce(0) { $0 + rawWords[$1].count } : 0
        let rawYouWords = asrDone ? segments.indices.filter { segments[$0].who == .you }.reduce(0) { $0 + rawWords[$1].count } : 0
        let shaky = labelsUnreliable ? " (unreliable)" : ""
        md += "| Setting | Leaked words\(shaky) | Your first words lost\(shaky) | Others removed (typical / overall) | Others stretches cut 20 dB+ | Your level | Your onset (median / worst) | Your tail (median / worst) | Your words lost\(shaky) | Gate open | CPU (one core = 100%) |\n"
        md += "|---|---|---|---|---|---|---|---|---|---|---|\n"
        for r in results {
            let name = r.config.name + " (" + Self.describe(r.config.settings) + ")" + (r.problem != nil ? " ⚠️" : "")
            let leaked = r.leakedWords.map { "\($0) of \(rawOthersWords)" } ?? "not counted"
            let lost = r.lostWords.map { "\($0) of \(rawYouWords)" } ?? "not counted"
            let firsts = r.firstWordsLost.map { "\($0) of \(firstWordsCounted)" } ?? "not counted"
            let open = r.gateOpen.map { String(format: "%.0f%%", $0 * 100) } ?? "n/a"
            md += "| \(name) | \(leaked) | \(firsts) | \(Self.fmt(r.othersRemovedMedianDB)) / \(Self.fmt(r.othersRemovedDB)) | \(r.othersRemovedDB == nil ? "n/a" : "\(r.othersStretchesRemoved) of \(others.count)") | \(Self.fmtSigned(r.youChangeDB)) | \(Self.fmtSigned(r.onsetMedianDB)) / \(Self.fmtSigned(r.onsetWorstDB)) | \(Self.fmtSigned(r.tailMedianDB)) / \(Self.fmtSigned(r.tailWorstDB)) | \(lost) | \(open) | \(String(format: "%.0f%%", r.cpuShare * 100)) |\n"
        }
        md += "\nLeaked words are colleagues' words recognised in the output while they spoke (mostly in your pauses). First words lost: the first word of your speech after each pause, missing from the output. Levels are compared with your output gain taken out, so 0 dB means unchanged; negative means quieter. Others removed: typical is the median stretch, overall is all of their speech together, where any colleague the filter misses dominates. Onset and tail are the first and last 300 ms of each stretch of your speech. Gate open: share of the time the gate let sound through. CPU is the measured processing time over the audio's length, everything on one thread (100% = one full core); live, the voice filter spreads over \(ModelCache.voiceThreads) threads, which finishes sooner but costs about the same CPU or more. Live slow chunks are in the diagnostics below.\n"
        for r in results where r.problem != nil {
            md += "\n⚠️ \(r.config.name): \(r.problem!).\n"
        }

        md += "\n## Advice\n\n"
        for a in advice() { md += "- \(a)\n" }

        md += "\n## Method notes\n\n"
        for n in notes { md += "- \(n)\n" }
        let sims = segments.compactMap(\.similarity)
        if !sims.isEmpty {
            let ys = you.compactMap(\.similarity), os = others.compactMap(\.similarity)
            md += "- Voice match similarity: you \(Self.spread(ys)); others \(Self.spread(os)). Distribution (all labelled stretches):\n"
            md += "\n```\n" + Self.histogram(sims, threshold: profile?.threshold) + "```\n\n"
        }
        for r in results {
            let restarts = r.voiceRestarts.map { ", voice filter restarted \($0) times by the gate" } ?? ""
            md += "- \(r.config.name): delay \(r.lagMs.map { String(format: "%.1f ms", $0) } ?? "not measurable (output silent)"), median chunk load \(String(format: "%.0f%%", r.medianLoad * 100)) of real time (p95 \(String(format: "%.0f%%", r.p95Load * 100))) over \(r.chunks) chunks\(restarts)\(r.voiceFilterRan || !r.config.settings.onlyMyVoice || !r.config.settings.isolation.usesVoiceFilter ? "" : ", voice filter did NOT run").\n"
        }
        md += "- The gates (level and speaker) run the app's own VoiceGate code: \(VoiceGate.lookAheadMs) ms look-ahead, \(VoiceGate.holdMs) ms hold, \(VoiceGate.fadeMs) ms fades, level window \(Int(VoiceGate.levelWindowDB)) dB below your trained speech level, speaker match every \(VoiceGate.embedEveryMs) ms over the last \(VoiceGate.embedWindowMs) ms while speech is heard. The speaker gate + voice filter runs the voice filter only while the gate is open, restarting it fresh each time the gate opens.\n"
        md += "- The replay runs each setting one after another on one thread at low priority, on this Mac as it is now, so processing times depend on what else was running.\n"
        md += "- Time taken: " + timings.map { "\($0.0) \(String(format: "%.1f s", $0.1))" }.joined(separator: ", ") + ".\n"

        md += "\n<details>\n<summary>Stretch by stretch, with transcripts</summary>\n\n"
        md += "| Time | Who | Similarity | Level in | " + results.map { "\($0.config.name) change" }.joined(separator: " | ") + " |\n"
        md += "|---|---|---|---|" + String(repeating: "---|", count: results.count) + "\n"
        for s in segments {
            let lin = Self.level(input.raw48k, [s.range])
            let changes = results.map { r in Self.fmtSigned(Self.level(r.aligned, [s.range]) - lin - r.config.settings.outputGainDB) }
            md += "| \(Self.clock(Double(s.range.lowerBound) / Double(rate), tenths: true))–\(Self.clock(Double(s.range.upperBound) / Double(rate), tenths: true)) | \(s.who.rawValue) | \(s.similarity.map { String(format: "%.2f", $0) } ?? "") | \(String(format: "%.1f dB", lin)) | " + changes.joined(separator: " | ") + " |\n"
        }
        if asrDone {
            md += "\n### Transcripts\n\n"
            for (i, s) in segments.enumerated() where s.who != .unlabelled {
                let original = rawWords[i].map(\.text).joined(separator: " ")
                md += "**\(Self.clock(Double(s.range.lowerBound) / Double(rate), tenths: true)) \(s.who.rawValue)**\n"
                md += "- Original: \(original.isEmpty ? "(nothing recognised)" : original)\n"
                for r in results {
                    let t = r.words[i].map(\.text).joined(separator: " ")
                    md += "- \(r.config.name): \(t.isEmpty ? "(nothing recognised)" : t)\n"
                }
                md += "\n"
            }
        }
        md += "</details>\n"
        return md
    }

    func advice() -> [String] {
        var list: [String] = []
        let you = segments.filter { $0.who == .you }
        let others = segments.filter { $0.who == .others }

        // Input level: his speech peaks (99.9th percentile, so a single click doesn't count).
        if !you.isEmpty {
            var mags: [Float] = []
            for s in you { for k in stride(from: s.range.lowerBound, to: s.range.upperBound, by: 2) { mags.append(abs(input.raw48k[k])) } }
            mags.sort()
            let peak = dB(mags[min(mags.count - 1, mags.count * 999 / 1000)])
            let clipped = input.raw48k.reduce(0) { $0 + (abs($1) >= 0.999 ? 1 : 0) }
            if clipped > 10 || peak > -3 {
                list.append(String(format: "Input level: your speech peaks at %.0f dBFS%@. Turn the mic's input gain down a little.", peak, clipped > 10 ? " and the audio clips" : ""))
            } else if peak < -24 {
                list.append(String(format: "Input level: your speech peaks at only %.0f dBFS. Turn the mic's input gain up (or move the mic closer).", peak))
            } else {
                list.append(String(format: "Input level: your speech peaks at %.0f dBFS, which is fine.", peak))
            }
        }

        // Gap between him and others.
        if !you.isEmpty, !others.isEmpty {
            let gap = median(you.map { Self.level(input.raw48k, [$0.range]) }) - median(others.map { Self.level(input.raw48k, [$0.range]) })
            list.append(String(format: "%@efore any processing, you are %.0f dB louder than others at the mic (median). %@",
                               labelsUnreliable ? "If the voice labels are right (they may not be, see the warning), b" : "B", gap,
                               gap < 10 ? "That's a small gap, so the models have to work hard." : "That's a healthy gap."))
        }

        // Best configuration: only when the labels can be trusted.
        if labelsUnreliable {
            list.append("No best setting is suggested: the app couldn't reliably tell your voice from others in this recording (see the warning at the top), so the comparison could point the wrong way.")
        } else if labelsUnjudgeable {
            list.append("No best setting is suggested: this recording didn't give both your voice and others' to compare (see the note at the top).")
        } else if let best = bestConfig() {
            list.append("Best setting here: **\(best.config.name)** (\(Self.describe(best.config.settings))). \(reason(for: best))")
        }

        // Training quality: the training itself, then how it matched here.
        if let p = profile {
            var line = "Your voice training: \(p.qualityLine.lowercased())."
            if p.quality == .poor { line += " Retrain recommended: sit and speak as you do when dictating, with nobody else talking." }
            if let level = p.levelAdvice { line += " Training level: " + level }
            list.append(line)
        }
        let ys = you.compactMap(\.similarity)
        if !ys.isEmpty {
            let m = median(ys)
            if m < ReplayEngine.weakTrainingSimilarity {
                list.append(String(format: "Your voice training matches your speech here only weakly (median similarity %.2f). Retrain your voice in Settings, sitting and speaking as you normally do when dictating.", m))
            } else {
                list.append(String(format: "Your voice training matches your speech well (median similarity %.2f).", m))
            }
        }

        // Hardware options: only ever "try it".
        if !labelsUnreliable, let current = results.first, let removed = current.othersRemovedDB, removed < 20 || (current.leakedWords ?? 0) > 0 {
            list.append("Colleagues still come through with your settings. It may be worth trying your headset's own noise cancelling, or macOS Mic Mode \"Voice Isolation\" (Control Centre while dictating), then running another report to compare.")
        }
        return list
    }

    /// Fewest leaked plus lost words when words were counted, otherwise most of others
    /// removed (overall) without costing more than 6 dB of your speech. Speed isn't judged
    /// here: the one-thread replay can't tell whether a setting keeps up live (the
    /// diagnostics can). His current settings win unless another is clearly better, so a
    /// difference of a word or two never sends him to change settings.
    func bestConfig() -> ConfigResult? {
        let usable = results.filter { $0.problem == nil }
        guard !usable.isEmpty else { return nil }
        let current = results.first.flatMap { $0.problem == nil ? $0 : nil }
        if asrDone {
            func words(_ r: ConfigResult) -> Int { (r.leakedWords ?? 0) + (r.lostWords ?? 0) }
            let best = usable.min { a, b in
                words(a) != words(b) ? words(a) < words(b) : (a.othersRemovedDB ?? 0) > (b.othersRemovedDB ?? 0)
            }!
            if let current, words(current) - words(best) < max(3, words(current) / 10) { return current }
            return best
        }
        let safe = usable.filter { ($0.youChangeDB ?? 0) > -6 && ($0.onsetMedianDB ?? 0) > -6 }
        let best = (safe.isEmpty ? usable : safe).max { ($0.othersRemovedDB ?? 0) < ($1.othersRemovedDB ?? 0) }!
        if let current, safe.contains(where: { $0.config.name == current.config.name }),
           (best.othersRemovedDB ?? 0) - (current.othersRemovedDB ?? 0) < 3 { return current }
        return best
    }

    func reason(for r: ConfigResult) -> String {
        var parts: [String] = []
        if let d = r.othersRemovedMedianDB, let all = r.othersRemovedDB {
            parts.append(String(format: "it cut a typical stretch of the others by %.0f dB (%.0f dB over all of their speech)", d, all))
        }
        if let l = r.leakedWords { parts.append("let \(l) of their words through") }
        if let l = r.lostWords { parts.append("changed or lost \(l) of yours") }
        if let f = r.firstWordsLost { parts.append("lost the first word after a pause \(f) of \(firstWordsCounted) times") }
        if let o = r.onsetMedianDB { parts.append(String(format: "and changed the start of your speech by %@ dB", Self.signed(o))) }
        var s = parts.isEmpty ? "" : "In this replay " + parts.joined(separator: ", ") + "."
        if r.config.name == results.first?.config.name { s += " That's what you already use; no other setting did clearly better." }
        else { s += " Try it in Settings, dictate as usual for a while, then create another report to confirm." }
        return s
    }

    // MARK: Formatting

    static func describe(_ s: ReplaySettings) -> String {
        "\(s.chunkMs) ms, noise removal \(s.removeNoise ? "on" : "off"), only my voice \(s.onlyMyVoice ? s.isolation.title.lowercased() : "off")"
    }
    static func fmt(_ v: Float?) -> String { v.map { String(format: "%.1f dB", $0) } ?? "n/a" }
    static func fmtSigned(_ v: Float?) -> String { v.map { signed($0) + " dB" } ?? "n/a" }
    static func signed(_ v: Float) -> String { String(format: "%+.1f", v) }
    static func clock(_ seconds: Double, tenths: Bool = false) -> String {
        let m = Int(seconds) / 60
        let s = seconds - Double(m * 60)
        return tenths ? String(format: "%d:%04.1f", m, s) : String(format: "%d:%02d", m, Int(s.rounded()))
    }
    static func spread(_ v: [Float]) -> String {
        guard !v.isEmpty else { return "none" }
        let s = v.sorted()
        return String(format: "min %.2f, median %.2f, max %.2f (%d)", s.first!, median(s), s.last!, s.count)
    }
    static func histogram(_ v: [Float], threshold: Float?) -> String {
        var out = ""
        var lo: Float = -0.2
        while lo < 1 {
            let n = v.filter { $0 >= lo && $0 < lo + 0.1 }.count
            let marker = threshold.map { lo <= $0 && $0 < lo + 0.1 } == true ? "  <- threshold" : ""
            out += String(format: "%5.1f to %4.1f  %@%@\n", lo, lo + 0.1, String(repeating: "#", count: n), marker)
            lo += 0.1
        }
        return out
    }
}

private extension ReplaySettings {
    func same(as o: ReplaySettings) -> Bool {
        chunkMs == o.chunkMs && removeNoise == o.removeNoise && onlyMyVoice == o.onlyMyVoice
            && (!onlyMyVoice || isolation == o.isolation) && outputGainDB == o.outputGainDB
    }
}

private func rms(_ x: ArraySlice<Float>) -> Float {
    guard !x.isEmpty else { return 0 }
    var s: Float = 0
    for v in x { s += v * v }
    return (s / Float(x.count)).squareRoot()
}

private func dB(_ v: Float) -> Float { 20 * log10(max(v, 1e-6)) }

private func median(_ v: [Float]) -> Float {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

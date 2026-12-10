import Foundation

/// How "Only my voice" keeps other people out (Promostrat fork, 10 Dec 2026). Persisted as
/// the raw value, so the names must not change.
enum IsolationMode: String, CaseIterable, Identifiable {
    /// VoxLock separates his voice from others continuously (about 2 CPU cores, all day).
    case voiceFilter
    /// Lets sound through only while it is about as loud as his trained speech.
    case levelGate
    /// Lets sound through only while a voice matching his training is speaking.
    case speakerGate
    /// Speaker gate, and VoxLock only while the gate is open (silence otherwise).
    case speakerGateVoiceFilter

    var id: String { rawValue }

    var title: String {
        switch self {
        case .voiceFilter: return "Voice filter"
        case .levelGate: return "Level gate"
        case .speakerGate: return "Speaker gate"
        case .speakerGateVoiceFilter: return "Speaker gate + voice filter"
        }
    }

    /// One plain sentence for the menu panel.
    var caption: String {
        switch self {
        case .voiceFilter:
            return "Removes other voices all the time, even while you talk. Heaviest: about 2 CPU cores whenever an app listens."
        case .levelGate:
            return "Lets sound through only while it's about as loud as you on this mic, so quieter colleagues are muted. Lightest. Retrain if you change the mic's gain."
        case .speakerGate:
            return "Lets sound through only while a voice that matches yours is talking, so your pauses stay silent. Light on CPU."
        case .speakerGateVoiceFilter:
            return "The speaker gate, plus the voice filter while you talk, to also remove voices over yours. Heavy only while you talk."
        }
    }

    var usesVoiceFilter: Bool { self == .voiceFilter || self == .speakerGateVoiceFilter }

    var gateKind: VoiceGate.Kind? {
        switch self {
        case .voiceFilter: return nil
        case .levelGate: return .level
        case .speakerGate, .speakerGateVoiceFilter: return .speaker
        }
    }
}

/// Streaming voice gate, used by both the live `Processor` and the replay report, so the
/// report measures exactly what runs live. Input: 48 kHz mono blocks. Output: the same
/// number of samples, delayed by `lookAheadMs`, either passed through or silenced.
///
/// The delay is what keeps his first word: the gate decides on the newest audio, but
/// applies the decision to audio 300 ms older, so it is already open when the first
/// syllable comes out. After speech it stays open for `holdMs`, so word tails and short
/// pauses between words pass untouched. Opening and closing fade over `fadeMs` (no clicks).
///
/// Decisions are made per 10 ms frame:
///   - Level gate: the short-term level (`levelSpanMs`) is within `levelWindowDB` of his
///     typical speech level (from his training on this mic), with hysteresis, and the Silero speech detector hears
///     speech (so a door bang isn't let through). Without the detector it gates on level only.
///   - Speaker gate: the detector hears speech, and his voice is confirmed by a speaker
///     embedding of the most recent `embedWindowMs` of audio, recomputed every
///     `embedEveryMs`, only while speech is present (never in silence). A fresh stretch of
///     speech has no embedding for its first `firstEmbedMs`; until then a wider level rule
///     (`firstMomentsWindowDB`) decides, and the first verdict then corrects the frames
///     still inside the look-ahead.
/// Not thread-safe: create and use on one thread.
final class VoiceGate {
    enum Kind { case level, speaker }

    // All timing and thresholds in one place.
    static let rate = 48000
    static let lookAheadMs = 300
    static let holdMs = 400
    static let fadeMs = 10
    static let frameMs = 10
    /// Short-term level: RMS over this long, updated every frame. Shorter windows follow
    /// single syllables, so a quieter colleague's loud syllables cross the line.
    static let levelSpanMs = 200
    /// Level gate: open within this many dB of his typical speech level. The brief's 12 dB
    /// let colleagues 15 dB quieter through on the synthetic bench (10 Dec 2026): their
    /// loudest 200 ms reach 8 to 9 dB below his typical level, and one such moment opens
    /// the gate for 700 ms (look-ahead plus hold). 6 dB shut them out and kept all of his
    /// sentences; the cost is that dictating 6 dB quieter than the training closes the gate.
    static let levelWindowDB: Float = 6
    /// Once open on level, stay open down to this much further below.
    static let levelHysteresisDB: Float = 3
    /// Speaker gate, before the first voice match of a fresh stretch of speech (its first
    /// 0.5 s): open if within this many dB of his typical level. Wider than the level gate's
    /// window, because the voice match corrects it moments later: a colleague can leak at
    /// most ~0.2 s, while his own first word is kept even when he speaks well below his
    /// training level (with 6 dB, his first 300 ms lost ~9 dB once he spoke 9 dB quieter).
    static let firstMomentsWindowDB: Float = 12
    /// The similarity at or above which a voice counts as his is personal: it comes from his
    /// training on each mic (`VoiceProfile.personalThreshold`, used by the replay report too).
    static let embedEveryMs = 250
    static let embedWindowMs = 1000
    /// First embedding of a fresh stretch of speech: below ~0.5 s the embedding is too
    /// noisy to trust (his 0.3 s windows scored as low as 0.04 on the bench).
    static let firstEmbedMs = 500
    /// The detector only reports speech after ~0.1 s plus one 32 ms window; when it does,
    /// this much earlier audio is marked as speech too.
    static let detectorLeadMs = 150

    /// What the gate knows about his voice on one mic, from his training recording.
    struct Reference {
        var speechLevelDB: Float
        /// His voice (reference embedding, quality and personal threshold); nil for a
        /// level-only reference.
        var voice: VoiceProfile?
        var embedding: [Float]? { voice?.embedding }
    }

    /// His typical speech level (median short-term level of the speech in the training
    /// recording, measured exactly as the live gate measures) and, when an embedder is
    /// asked, his voice profile from `voiceProfile` (the live path passes a cache lookup that
    /// never builds; the replay report may build). Fails when the training's speech level
    /// can't be measured, or the voice profile isn't available.
    static func reference(sample48k: [Float],
                          voiceProfile: (() -> Result<VoiceProfile, VoiceProfile.Failure>)?) -> Result<Reference, VoiceProfile.Failure> {
        let frame = rate * frameMs / 1000
        var meter = LevelMeter()
        var levels: [Float] = []
        var i = 0
        while i + frame <= sample48k.count {
            var e: Float = 0
            for v in sample48k[i..<i + frame] { e += v * v }
            levels.append(meter.add(frameEnergy: e / Float(frame)))
            i += frame
        }
        levels.removeFirst(min(levels.count, levelSpanMs / frameMs - 1)) // until the window is full
        guard levels.count >= 100 else { return .failure(.noSpeechLevel) }
        let sorted = levels.sorted()
        let loud = sorted[sorted.count * 95 / 100]
        // Speech frames: within 25 dB of the loudest 5%. Pauses and breaths fall below.
        let speech = sorted.filter { $0 >= loud - 25 }
        guard loud > -70, !speech.isEmpty else { return .failure(.noSpeechLevel) }
        var ref = Reference(speechLevelDB: speech[speech.count / 2], voice: nil)
        if let voiceProfile {
            switch voiceProfile() {
            case let .success(p): ref.voice = p
            case let .failure(f): return .failure(f)
            }
        }
        return .success(ref)
    }

    let kind: Kind
    let reference: Reference
    private let detector: LiveSpeechDetector?
    private let embedder: SpeakerEmbedder?
    private let downsampler: StreamResampler

    private let frameSize = VoiceGate.rate * VoiceGate.frameMs / 1000
    private let aheadSamples = VoiceGate.rate * VoiceGate.lookAheadMs / 1000
    private let aheadFrames = VoiceGate.lookAheadMs / VoiceGate.frameMs
    private let holdFrames = VoiceGate.holdMs / VoiceGate.frameMs
    private let leadFrames = VoiceGate.detectorLeadMs / VoiceGate.frameMs
    private let embedEveryFrames = VoiceGate.embedEveryMs / VoiceGate.frameMs
    private let firstEmbedFrames = VoiceGate.firstEmbedMs / VoiceGate.frameMs
    private let fadeStep = 1 / Float(VoiceGate.rate * VoiceGate.fadeMs / 1000)
    private let openDB: Float
    private let closeDB: Float
    private let nearDB: Float
    /// Speaker gate: his personal threshold (from his training).
    let speakerThreshold: Float

    // Delay line: what goes out is the input from `lookAheadMs` ago.
    private var delay: [Float] = []
    private var frameFill = 0               // samples of the current frame received
    private var frameEnergy: Float = 0
    private var meter = LevelMeter()
    private var pending16: [Float] = []     // 16 kHz audio not yet given to the detector
    private var history16: [Float] = []     // newest 16 kHz audio, for embeddings

    // Per-frame decisions, in a ring long enough for the look-ahead plus the hold.
    private let ringSize: Int
    private var speech: [Bool]
    private var loud: [Bool]
    private var nearHim: [Bool]             // within firstMomentsWindowDB of his level
    private var open: [Bool]
    private var framesDone = 0              // frames analysed so far
    private var lastLoud = false
    private var lastSpeechFrame = Int.min / 2
    private var detectorWasOn = false

    // Speaker gate: the current stretch of speech (gaps shorter than the hold join up).
    private enum Verdict { case unknown, him, notHim }
    private var runStart = 0
    private var verdict = Verdict.unknown
    private var lastEmbedFrame = Int.min / 2

    // Output side.
    private var outFrame = -1
    private var outTarget = false
    private var gain: Float = 0
    private(set) var lastBlockOpen = false
    /// Samples output, and how many of them were (partly) open.
    private(set) var samplesOut = 0
    private(set) var samplesOpen = 0
    /// Embeddings computed (to check they only run while someone speaks).
    private(set) var embeddingsRun = 0
    /// Every similarity computed, for the replay report.
    private(set) var similarities: [Float] = []
    /// The newest similarity of the current stretch of speech (nil until the first match).
    private var currentSimilarity: Float?

    /// nil if the gate can't work: the speaker gate needs the detector, the embedder and an
    /// embedding of his voice. The level gate works without the detector (level only).
    init?(kind: Kind, reference: Reference, detector: LiveSpeechDetector?, embedder: SpeakerEmbedder?) {
        if kind == .speaker, detector == nil || embedder == nil || reference.voice == nil { return nil }
        guard let rs = StreamResampler(from: Double(Self.rate), to: Double(LiveSpeechDetector.sampleRate)) else { return nil }
        self.kind = kind
        self.reference = reference
        self.detector = detector
        self.embedder = kind == .speaker ? embedder : nil
        self.downsampler = rs
        openDB = reference.speechLevelDB - Self.levelWindowDB
        closeDB = openDB - Self.levelHysteresisDB
        nearDB = reference.speechLevelDB - Self.firstMomentsWindowDB
        speakerThreshold = reference.voice?.threshold ?? 1
        ringSize = aheadFrames + holdFrames + leadFrames + 4
        speech = [Bool](repeating: false, count: ringSize)
        loud = speech
        nearHim = speech
        open = speech
        reset()
    }

    /// Whether the speech detector is in use (the level gate can run without it).
    var hasDetector: Bool { detector != nil }

    /// Share of output samples the gate let through (fully or fading).
    var openFraction: Double { samplesOut == 0 ? 0 : Double(samplesOpen) / Double(samplesOut) }

    /// Back to closed and empty: the next audio starts a fresh look-ahead.
    func reset() {
        detector?.reset()
        downsampler.reset()
        delay = [Float](repeating: 0, count: aheadSamples)
        frameFill = 0
        frameEnergy = 0
        meter = LevelMeter()
        pending16 = []
        history16 = []
        for i in 0..<ringSize { speech[i] = false; loud[i] = false; nearHim[i] = false; open[i] = false }
        framesDone = 0
        lastLoud = false
        lastSpeechFrame = Int.min / 2
        detectorWasOn = false
        runStart = 0
        verdict = .unknown
        lastEmbedFrame = Int.min / 2
        currentSimilarity = nil
        outFrame = -1
        outTarget = false
        gain = 0
        lastBlockOpen = false
    }

    /// Feeds one block; returns the same number of samples, `lookAheadMs` older, gated.
    func process(_ block: [Float]) -> [Float] {
        guard !block.isEmpty else { return [] }
        pending16.append(contentsOf: downsampler.process(block))

        // Analyse every completed 10 ms frame.
        for x in block {
            frameEnergy += x * x
            frameFill += 1
            if frameFill == frameSize {
                analyseFrame(levelDB: meter.add(frameEnergy: frameEnergy / Float(frameSize)))
                frameFill = 0
                frameEnergy = 0
            }
        }

        // Output: the delayed audio, with the gain following each frame's decision.
        delay.append(contentsOf: block)
        var out = Array(delay.prefix(block.count))
        delay.removeFirst(block.count)
        var anyOpen = false
        for i in out.indices {
            let inputIndex = samplesOut - aheadSamples
            if inputIndex >= 0 {
                let f = inputIndex / frameSize
                if f != outFrame {
                    outFrame = f
                    outTarget = target(forFrame: f)
                }
            }
            if inputIndex < 0 { gain = 0 }
            else if outTarget { gain = min(1, gain + fadeStep) }
            else { gain = max(0, gain - fadeStep) }
            out[i] *= gain
            samplesOut += 1
            if gain > 0 {
                samplesOpen += 1
                anyOpen = true
            }
        }
        lastBlockOpen = anyOpen
        return out
    }

    /// What the gate is doing right now, for the panel's live readout.
    struct LiveMatch: Equatable {
        var usesVoiceMatch: Bool
        /// Someone is talking (or was, within the hold).
        var hearingSpeech: Bool
        /// Newest voice match of the current stretch; nil before the first one.
        var similarity: Float?
        var threshold: Float
        var open: Bool
    }

    /// Cheap (a few comparisons); safe to call after every block on the processing thread.
    var liveMatch: LiveMatch {
        let hearing = framesDone > 0 && framesDone - 1 - lastSpeechFrame <= holdFrames
        return LiveMatch(usesVoiceMatch: kind == .speaker, hearingSpeech: hearing,
                         similarity: hearing ? currentSimilarity : nil,
                         threshold: speakerThreshold, open: lastBlockOpen)
    }

    // MARK: Decisions

    private func slot(_ frame: Int) -> Int { ((frame % ringSize) + ringSize) % ringSize }

    /// Open if any decided frame from `holdMs` before to `lookAheadMs` after says so.
    private func target(forFrame f: Int) -> Bool {
        let lo = max(0, f - holdFrames, framesDone - ringSize)
        let hi = min(framesDone - 1, f + aheadFrames)
        guard lo <= hi else { return false }
        for k in lo...hi where open[slot(k)] { return true }
        return false
    }

    private func analyseFrame(levelDB: Float) {
        let f = framesDone
        framesDone += 1

        // Level, with hysteresis.
        let isLoud = levelDB >= openDB || (lastLoud && levelDB >= closeDB)
        lastLoud = isLoud
        loud[slot(f)] = isLoud
        nearHim[slot(f)] = levelDB >= nearDB

        // Speech detector, on this frame's share of the 16 kHz audio.
        // (Without a detector, the level gate treats loud frames as speech.)
        let n = min(pending16.count, LiveSpeechDetector.sampleRate * Self.frameMs / 1000)
        let isSpeech = detector?.accept(pending16[0..<n]) ?? isLoud
        history16.append(contentsOf: pending16[0..<n])
        pending16.removeFirst(n)
        let keep16 = LiveSpeechDetector.sampleRate * Self.embedWindowMs / 1000
        if history16.count > keep16 * 2 { history16.removeFirst(history16.count - keep16) }

        speech[slot(f)] = isSpeech
        var first = f
        if isSpeech, !detectorWasOn, detector != nil {
            // The detector reports speech late: mark the lead-in as speech too.
            first = max(0, f - leadFrames, framesDone - ringSize)
            for k in first..<f { speech[slot(k)] = true }
        }
        detectorWasOn = isSpeech

        if isSpeech {
            // A gap longer than the hold starts a fresh stretch of speech.
            if first - lastSpeechFrame > holdFrames {
                runStart = first
                verdict = .unknown
                lastEmbedFrame = Int.min / 2
                currentSimilarity = nil
            }
            lastSpeechFrame = f
        }
        for k in first...f { open[slot(k)] = decide(k) }

        if kind == .speaker, isSpeech { checkSpeaker(at: f) }
    }

    private func decide(_ k: Int) -> Bool {
        let s = slot(k)
        switch kind {
        case .level:
            return loud[s] && speech[s]
        case .speaker:
            guard speech[s] else { return false }
            switch verdict {
            case .him: return true
            case .notHim: return false
            case .unknown: return nearHim[s]
            }
        }
    }

    /// Embeds the newest audio when it's time, and applies a changed verdict to the frames
    /// still waiting in the look-ahead.
    private func checkSpeaker(at f: Int) {
        guard let embedder, let ref = reference.embedding else { return }
        let runFrames = f - runStart + 1
        let due = verdict == .unknown ? runFrames >= firstEmbedFrames : f - lastEmbedFrame >= embedEveryFrames
        guard due else { return }
        lastEmbedFrame = f
        let perFrame = LiveSpeechDetector.sampleRate * Self.frameMs / 1000
        let window = min(LiveSpeechDetector.sampleRate * Self.embedWindowMs / 1000, (runFrames + 10) * perFrame, history16.count)
        guard window > 0, let e = embedder.embedding(history16.suffix(window)) else { return }
        embeddingsRun += 1
        let sim = SpeakerEmbedder.cosine(e, ref)
        similarities.append(sim)
        currentSimilarity = sim
        let now: Verdict = sim >= speakerThreshold ? .him : .notHim
        guard now != verdict else { return }
        let was = verdict
        verdict = now
        let oldest = max(runStart, framesDone - ringSize)
        switch (was, now) {
        case (_, .him):
            // His voice: open what the level rule kept shut and hasn't gone out yet.
            for k in max(oldest, f - aheadFrames)...f { open[slot(k)] = speech[slot(k)] }
        case (.unknown, .notHim):
            // Someone else from the start: close this stretch, hold included.
            for k in oldest...f { open[slot(k)] = false }
        default:
            // He was talking and the window now sounds like someone else: stop opening
            // new frames but leave his tail and the hold alone (never clip his words).
            break
        }
    }

    // MARK: Helpers

    /// Short-term level in dBFS: mean power of the last `levelSpanMs` of 10 ms frames.
    struct LevelMeter {
        private var powers = [Float](repeating: 0, count: VoiceGate.levelSpanMs / VoiceGate.frameMs)
        private var next = 0
        private var sum: Double = 0

        /// Adds one frame's mean power (mean of squares); returns the window's level.
        mutating func add(frameEnergy p: Float) -> Float {
            sum += Double(p) - Double(powers[next])
            powers[next] = p
            next = (next + 1) % powers.count
            return 10 * log10(max(Float(max(sum, 0)) / Float(powers.count), 1e-12))
        }
    }
}

/// "Only my voice" processing after noise removal, shared by the live `Processor` and the
/// replay report: VoxLock alone, a gate alone, or the speaker gate with VoxLock running
/// only while the gate is open.
///
/// VoxLock across closed stretches (speaker gate + voice filter): it is not fed while the
/// gate is shut (that is the saving), and it is reset when the gate reopens, so it starts
/// clean rather than from a state minutes old. The gate opens `VoiceGate.lookAheadMs` before
/// his first word, so VoxLock gets that much lead-in audio before he speaks. VoxLock holds
/// back a few ms of audio internally; when the gate shuts, that many zeros are added so the
/// output keeps exactly the input's length and timing (the gate has faded to silence by then).
final class IsolationStage {
    let mode: IsolationMode
    let gate: VoiceGate?
    private let voice: StreamingDenoiser?
    private let upsampler: StreamResampler?
    private var voiceRunning = false
    private var fedSinceOpen = 0
    private var madeSinceOpen = 0
    /// How many times VoxLock was restarted by the gate opening.
    private(set) var voiceRestarts = 0
    /// 48 kHz samples VoxLock processed (to compare its share of the time).
    private(set) var voiceSamples = 0

    /// `voice` must already hold his voice sample. Returns nil when the mode needs a part
    /// that is missing (the caller reports why).
    init?(mode: IsolationMode, gate: VoiceGate?, voice: StreamingDenoiser?) {
        if mode.gateKind != nil, gate == nil { return nil }
        if mode.usesVoiceFilter, voice == nil { return nil }
        self.mode = mode
        self.gate = mode.gateKind != nil ? gate : nil
        self.voice = mode.usesVoiceFilter ? voice : nil
        if let v = self.voice {
            guard let up = StreamResampler(from: Double(v.modelSampleRate), to: Double(VoiceGate.rate)) else { return nil }
            upsampler = up
        } else {
            upsampler = nil
        }
    }

    func reset() {
        gate?.reset()
        voice?.reset()
        upsampler?.reset()
        voiceRunning = false
        fedSinceOpen = 0
        madeSinceOpen = 0
    }

    /// One 48 kHz block in; 48 kHz out (same length for the gates; VoxLock's output may be
    /// a little shorter or longer per block while its buffers settle, as before).
    func process(_ block: [Float]) -> [Float] {
        switch mode {
        case .voiceFilter:
            return isolate(block)
        case .levelGate, .speakerGate:
            return gate?.process(block) ?? block
        case .speakerGateVoiceFilter:
            guard let gate else { return block }
            let gated = gate.process(block)
            if gate.lastBlockOpen {
                if !voiceRunning {
                    voice?.reset()
                    upsampler?.reset()
                    voiceRunning = true
                    voiceRestarts += 1
                    fedSinceOpen = 0
                    madeSinceOpen = 0
                }
                let out = isolate(gated)
                fedSinceOpen += gated.count
                madeSinceOpen += out.count
                return out
            }
            var out = [Float](repeating: 0, count: gated.count)
            if voiceRunning {
                // Make up what VoxLock still held, so timing stays exact.
                voiceRunning = false
                out += [Float](repeating: 0, count: max(0, fedSinceOpen - madeSinceOpen))
            }
            return out
        }
    }

    private func isolate(_ block: [Float]) -> [Float] {
        guard let voice, let upsampler else { return block }
        voiceSamples += block.count
        let isolated = voice.process(block, sampleRate: VoiceGate.rate)
        return isolated.isEmpty ? [] : upsampler.process(isolated)
    }
}

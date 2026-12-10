import Foundation

/// His voice as the speaker gate and the replay report see it, built once from his
/// training recording on one mic (Promostrat fork, 10 Dec 2026).
///
/// Why: the first real replay report showed one whole-recording embedding matching his
/// own live speech only weakly (0.19 to 0.58 against a fixed 0.45). Now:
///   - **Reference:** the training's speech (Silero VAD; pauses dropped) is cut into
///     overlapping 1.5 s windows (0.75 s apart); each window's voice embedding is scaled to
///     unit length and the mean, scaled to unit length again, is the reference. Averaging
///     many short windows matches short live windows better than one embedding of the whole
///     recording, and no single cough or breath dominates.
///   - **Quality check:** separate 1 s windows (the live gate's window length, so the score
///     predicts what the gate sees) are each compared with a reference built from the
///     1.5 s windows that do NOT overlap that 1 s window (leave-one-out; overlapping
///     windows share audio and would flatter the score). Median and 10th percentile of
///     those similarities say how consistently the reference recognises him.
///   - **Personal threshold:** `personalThreshold(low:)`, the one rule both the live gate and
///     the replay report use.
struct VoiceProfile: Codable, Equatable {
    /// Bumped when the way a profile is built changes, so cached ones are rebuilt.
    static let currentVersion = 1

    static let referenceWindowMs = 1500
    static let referenceHopMs = 750
    /// Same length as the live gate's voice match window.
    static let checkWindowMs = VoiceGate.embedWindowMs
    static let checkHopMs = 1000
    /// Less speech than this can't give a trustworthy reference or score.
    static let minSpeechSeconds = 4.0
    static let minCheckWindows = 4

    // Personal threshold (see `personalThreshold`).
    static let thresholdMargin: Float = 0.10
    static let thresholdFloor: Float = 0.35
    static let thresholdCeiling: Float = 0.45

    // Training level advice, same lines as the replay report's input-level advice.
    static let quietSpeechPeakDB: Float = -24
    static let clipPeakDB: Float = 20 * log10(MicMeter.clipLevel) // -1 dBFS, as the meter

    var version: Int
    /// Fingerprint of the training sample this was built from.
    var sampleKey: String
    /// Unit length.
    var embedding: [Float]
    var referenceWindows: Int
    var checkWindows: Int
    /// Leave-one-out similarity of his 1 s windows: median and 10th percentile.
    var matchMedian: Float
    var matchLow: Float
    /// Similarity at or above which a voice counts as his, for this training. Computed, not
    /// stored, so a cached profile always follows the current rule.
    var threshold: Float { Self.personalThreshold(low: matchLow) }
    var speechSeconds: Double
    /// His speech peaks (99.9th percentile of the speech, so one click doesn't count) and
    /// the recording's true sample peak, in dBFS.
    var speechPeakDB: Float
    var maxPeakDB: Float

    enum Quality: String {
        case good, fair, poor
    }

    /// Good: his windows match consistently (median 0.65+, low tenth 0.55+). Poor: half of
    /// them under 0.50 or a tenth under 0.40, where colleagues on the synthetic bench
    /// scored (up to 0.40): the gate then cuts his words or needs a threshold that lets
    /// others through. Fair in between.
    var quality: Quality {
        if matchMedian >= 0.65 && matchLow >= 0.55 { return .good }
        if matchMedian < 0.50 || matchLow < 0.40 { return .poor }
        return .fair
    }

    var clipped: Bool { maxPeakDB >= Self.clipPeakDB }
    var quiet: Bool { speechPeakDB < Self.quietSpeechPeakDB }

    /// "Recognises you: fair (0.58 typical, 0.47 low)": the median match of his own windows
    /// and the 10th percentile, since the label depends on both.
    var qualityLine: String {
        String(format: "Recognises you: %@ (%.2f typical, %.2f low)", quality.rawValue, matchMedian, matchLow)
    }

    /// Plain advice about the training's level, or nil when it's fine.
    var levelAdvice: String? {
        if clipped {
            return "Too loud: the recording clipped. Turn the mic gain down and record again."
        }
        if quiet {
            return String(format: "Quiet (your speech peaked at %.0f dBFS): turn the mic gain up and record again.", speechPeakDB)
        }
        return nil
    }

    /// One line for the diagnostics log (no device names or UIDs here; the caller adds the mic name).
    var logLine: String {
        String(format: "recognises you %@ (median %.2f, low tenth %.2f, %d checks, %d reference windows, %.1f s of speech), threshold %.2f, speech peak %.1f dBFS, max peak %.1f dBFS%@",
               quality.rawValue, matchMedian, matchLow, checkWindows, referenceWindows, speechSeconds,
               threshold, speechPeakDB, maxPeakDB, clipped ? ", CLIPPED" : "")
    }

    /// The speaker gate's threshold for one training: the 10th percentile of his own 1 s
    /// windows minus 0.10, kept between 0.35 and 0.45. The single source of truth: the live
    /// gate and the replay report both call this (through the profile).
    ///   - 10th percentile minus 0.10: ~90% of his training windows clear the line with room
    ///     to spare for live conditions (other position, room noise, dictation instead of
    ///     reading aloud), which score lower than the training itself.
    ///   - Ceiling 0.45, the fixed value used until now (tuned on the synthetic bench): a
    ///     consistent training never makes the gate stricter than that, because the failure
    ///     seen on his real audio was the gate cutting his own words (his live stretches
    ///     scored 0.47 to 0.58), and a stricter line would cut more.
    ///   - Floor 0.35: a lower line lets colleagues through. There are no recordings of his
    ///     colleagues to check against; on the synthetic bench, colleagues' 1 s windows
    ///     scored at most 0.42 and 90% of them under 0.35. A training that would need a lower
    ///     line is rated poor, and the app asks him to retrain rather than lowering the bar.
    static func personalThreshold(low: Float) -> Float {
        min(thresholdCeiling, max(thresholdFloor, low - thresholdMargin))
    }

    enum Failure: Error, Equatable {
        case modelsMissing
        case tooLittleSpeech(seconds: Double)
        case embeddingFailed
        /// The training's speech level can't be measured (silent, or far too quiet).
        case noSpeechLevel
        /// Not checked yet: a background check has been started (never stored).
        case notReady

        /// Plain words for the UI and the report.
        var message: String {
            switch self {
            case .modelsMissing:
                return "the speech models are missing from the app, so your training can't be checked. Reinstall the app."
            case let .tooLittleSpeech(seconds):
                return String(format: "only %.0f s of speech was heard in the training (at least %.0f s is needed). Record again, talking the whole time.", seconds, VoiceProfile.minSpeechSeconds)
            case .embeddingFailed:
                return "the voice matcher couldn't read the training. Record again."
            case .noSpeechLevel:
                return "the training is silent or far too quiet to measure your speech level. Turn the mic gain up and record again."
            case .notReady:
                return "your voice training on this mic is still being checked (a few seconds)."
            }
        }
    }

    // MARK: Building

    /// Builds the profile. Blocking (about 0.1 s of CPU per second of training on one
    /// thread); call off the main thread and never on the audio threads.
    static func build(sample48k: [Float], embedder: SpeakerEmbedder, detector: SpeechDetector) -> Result<VoiceProfile, Failure> {
        let rate = SpeakerEmbedder.sampleRate
        guard let rs = StreamResampler(from: 48000, to: Double(rate)) else { return .failure(.embeddingFailed) }
        let s16 = rs.process(sample48k)
        guard let segments = detector.segments(s16, isCancelled: { false }) else { return .failure(.embeddingFailed) }

        // Speech only, pauses dropped.
        var speech: [Float] = []
        speech.reserveCapacity(s16.count)
        for r in segments { speech.append(contentsOf: s16[r]) }
        let seconds = Double(speech.count) / Double(rate)
        guard seconds >= minSpeechSeconds else { return .failure(.tooLittleSpeech(seconds: seconds)) }

        // Reference windows.
        let refLen = rate * referenceWindowMs / 1000, refHop = rate * referenceHopMs / 1000
        var refStarts: [Int] = []
        var e: [[Float]] = []
        var start = 0
        while start + refLen <= speech.count {
            guard let v = embedder.embedding(speech[start..<start + refLen]) else { return .failure(.embeddingFailed) }
            refStarts.append(start)
            e.append(unit(v))
            start += refHop
        }
        guard e.count >= 3, let dim = e.first?.count else { return .failure(.tooLittleSpeech(seconds: seconds)) }
        var sum = [Float](repeating: 0, count: dim)
        for v in e { for k in 0..<dim { sum[k] += v[k] } }

        // Check windows, each against the reference windows that don't overlap it.
        let chkLen = rate * checkWindowMs / 1000, chkHop = rate * checkHopMs / 1000
        var sims: [Float] = []
        start = 0
        while start + chkLen <= speech.count {
            let lo = start, hi = start + chkLen
            var others = sum
            var used = e.count
            for (i, s) in refStarts.enumerated() where s < hi && s + refLen > lo {
                for k in 0..<dim { others[k] -= e[i][k] }
                used -= 1
            }
            if used >= 2, let v = embedder.embedding(speech[lo..<hi]) {
                sims.append(SpeakerEmbedder.cosine(v, others))
            }
            start += chkHop
        }
        guard sims.count >= minCheckWindows else { return .failure(.tooLittleSpeech(seconds: seconds)) }
        sims.sort()
        let med = sims.count % 2 == 1 ? sims[sims.count / 2] : (sims[sims.count / 2 - 1] + sims[sims.count / 2]) / 2
        let low = sims[Int(Double(sims.count - 1) * 0.1)]

        // Levels, on the 48 kHz recording.
        var mags: [Float] = []
        let ratio = 48000 / rate
        for r in segments {
            let lo = r.lowerBound * ratio, hi = min(sample48k.count, r.upperBound * ratio)
            if lo < hi { for k in stride(from: lo, to: hi, by: 2) { mags.append(abs(sample48k[k])) } }
        }
        mags.sort()
        let speechPeak = mags.isEmpty ? 0 : mags[min(mags.count - 1, mags.count * 999 / 1000)]
        let maxPeak = sample48k.reduce(Float(0)) { max($0, abs($1)) }

        return .success(VoiceProfile(
            version: currentVersion, sampleKey: key(for: sample48k), embedding: unit(sum),
            referenceWindows: e.count, checkWindows: sims.count, matchMedian: med, matchLow: low,
            speechSeconds: seconds,
            speechPeakDB: dB(speechPeak), maxPeakDB: dB(maxPeak)))
    }

    /// FNV-1a 64 over the sample's 32-bit words plus its length.
    static func key(for sample: [Float]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        sample.withUnsafeBytes { raw in
            for w in raw.bindMemory(to: UInt32.self) { hash = (hash ^ UInt64(w)) &* 0x100000001b3 }
        }
        return String(format: "%016llx-%d", hash, sample.count)
    }

    static func unit(_ v: [Float]) -> [Float] {
        var n: Float = 0
        for x in v { n += x * x }
        let s = 1 / max(1e-9, n.squareRoot())
        return v.map { $0 * s }
    }

    static func dB(_ v: Float) -> Float { 20 * log10(max(v, 1e-6)) }
}

/// How well one mic's voice training recognises him, as the app shows it.
enum VoiceCheck: Equatable {
    case checking
    case ready(VoiceProfile)
    /// Plain reason, shown as "Couldn't check how well it recognises you: <reason>".
    case failed(String)
}

/// Profiles cached on disk next to the voice samples, one file per training sample (keyed by
/// its fingerprint), owner-only. Computed once per training: the 1 s and 1.5 s windows of a
/// 30 s training take a few seconds of CPU, far too long for the processing thread, which
/// only ever asks `known(for:)` and has `ensure` build in the background on a miss.
enum VoiceProfileStore {
    /// Settable so a test harness never touches the app's folder.
    static var directory: URL = Diag.directory

    /// One build at a time, so two requests for the same training never build it twice
    /// side by side (the second finds the first's result).
    private static let buildLock = NSLock()
    /// Guards the state below and every profile file write or delete.
    private static let stateLock = NSLock()
    /// Trainings deleted or replaced: a build still running for one of them must not write
    /// its profile afterwards.
    private static var forgotten: Set<String> = []
    /// Failed builds, remembered for this run so a bad training isn't rebuilt at every
    /// dictation start.
    private static var failures: [String: VoiceProfile.Failure] = [:]
    private static var saveFailureLogged = false
    /// Background builds (`ensure`), one at a time.
    private static let buildQueue = DispatchQueue(label: "VoiceIsolator.VoiceProfile", qos: .utility)

    static func url(key: String) -> URL {
        directory.appendingPathComponent("voice-profile-\(key).json")
    }

    static func cached(for sample: [Float]) -> VoiceProfile? {
        cached(key: VoiceProfile.key(for: sample))
    }

    private static func cached(key: String) -> VoiceProfile? {
        guard let data = try? Data(contentsOf: url(key: key)),
              let p = try? JSONDecoder().decode(VoiceProfile.self, from: data),
              p.version == VoiceProfile.currentVersion, p.sampleKey == key
        else { return nil }
        return p
    }

    /// What is known without building: the cached profile, a failure remembered from this
    /// run, or nil (not checked yet). Cheap enough for the processing thread (one small
    /// file read and the fingerprint of the sample).
    static func known(for sample: [Float]) -> Result<VoiceProfile, VoiceProfile.Failure>? {
        let key = VoiceProfile.key(for: sample)
        if let p = cached(key: key) { return .success(p) }
        stateLock.lock()
        defer { stateLock.unlock() }
        return failures[key].map { .failure($0) }
    }

    /// Writes the profile unless its training has been deleted or replaced meanwhile.
    /// Returns whether it was written.
    @discardableResult
    static func save(_ p: VoiceProfile) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !forgotten.contains(p.sampleKey) else { return false }
        let file = url(key: p.sampleKey)
        var ok = false
        if let data = try? JSONEncoder().encode(p) {
            let tmp = file.path + ".tmp"
            unlink(tmp)
            let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 {
                ok = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) == data.count }
                close(fd)
                ok = ok && rename(tmp, file.path) == 0
                if !ok { unlink(tmp) }
            }
        }
        if !ok && !saveFailureLogged {
            // Logged once: the profile still works for this run, it is just rebuilt next time.
            saveFailureLogged = true
            Diag.error("voice profile couldn't be saved (error \(errno)); it will be rebuilt after a restart")
        }
        return ok
    }

    /// The training is deleted or replaced: remove its profile now, and make sure a build
    /// still running for it can't write one later.
    static func forget(_ sample: [Float]) {
        let key = VoiceProfile.key(for: sample)
        stateLock.lock()
        forgotten.insert(key)
        failures[key] = nil
        try? FileManager.default.removeItem(at: url(key: key))
        stateLock.unlock()
    }

    /// A new training is saved: its profile may be written (in case it was forgotten before).
    static func allow(_ sample: [Float]) {
        stateLock.lock()
        forgotten.remove(VoiceProfile.key(for: sample))
        stateLock.unlock()
    }

    /// The cached profile, or a new one built with the given models (and cached); failures
    /// are remembered for this run. Blocking: never call it on the processing thread. Without
    /// the models it fails loudly; it never falls back to a weaker method.
    static func loadOrBuild(sample: [Float], embedder: SpeakerEmbedder?, vadModel: URL?) -> Result<VoiceProfile, VoiceProfile.Failure> {
        buildLock.lock()
        defer { buildLock.unlock() }
        if let k = known(for: sample) { return k }
        let result: Result<VoiceProfile, VoiceProfile.Failure>
        if let embedder, let vadModel, let detector = SpeechDetector(model: vadModel) {
            result = VoiceProfile.build(sample48k: sample, embedder: embedder, detector: detector)
        } else {
            result = .failure(.modelsMissing)
        }
        switch result {
        case let .success(p): save(p)
        case let .failure(f):
            stateLock.lock()
            failures[VoiceProfile.key(for: sample)] = f
            stateLock.unlock()
        }
        return result
    }

    /// Builds the profile in the background if it isn't known yet (with its own one-thread
    /// models: the app's loaded ones belong to the processing thread). `completion` runs on
    /// the build queue.
    static func ensure(sample: [Float], speakerModel: URL?, vadModel: URL?,
                       completion: ((Result<VoiceProfile, VoiceProfile.Failure>) -> Void)? = nil) {
        buildQueue.async {
            if let k = known(for: sample) { completion?(k); return }
            let embedder = speakerModel.flatMap { SpeakerEmbedder(model: $0, threads: 1) }
            completion?(loadOrBuild(sample: sample, embedder: embedder, vadModel: vadModel))
        }
    }
}

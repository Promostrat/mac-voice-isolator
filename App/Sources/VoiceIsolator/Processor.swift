import CAudioIO
import Foundation

/// What the processing thread should do. Copied under a lock by the thread.
struct ProcessingOptions: Equatable {
    var enabled = true          // false = plain pass-through
    var removeNoise = true      // DPDFNet
    var onlyMyVoice = false     // needs a voice sample
    var isolation = IsolationMode.voiceFilter   // how "Only my voice" works
    var chunkMs = 40
    var outputGainDB: Float = 0
}

/// Model files shipped inside the app bundle.
struct ModelFiles {
    let noise: URL
    let voxEnroll: URL
    let voxChunk: URL
    /// Voice gate models (Silero VAD, WeSpeaker): nil when missing from the bundle. Only the
    /// gate modes need them, so the other modes still work without them.
    var vad: URL? = nil
    var speaker: URL? = nil

    var hasGateModels: Bool { vad != nil && speaker != nil }

    static func inBundle() -> ModelFiles? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Models") else { return nil }
        let fm = FileManager.default
        func optional(_ name: String) -> URL? {
            let u = base.appendingPathComponent(name)
            return fm.fileExists(atPath: u.path) ? u : nil
        }
        let files = ModelFiles(
            noise: base.appendingPathComponent("dpdfnet2_48khz_hr.onnx"),
            voxEnroll: base.appendingPathComponent("voxlock/enroll.onnx"),
            voxChunk: base.appendingPathComponent("voxlock/chunk_int8.onnx"),
            vad: optional("silero_vad.onnx"),
            speaker: optional("speaker.onnx"))
        guard fm.fileExists(atPath: files.noise.path),
              fm.fileExists(atPath: files.voxEnroll.path),
              fm.fileExists(atPath: files.voxChunk.path)
        else { return nil }
        return files
    }
}

/// Keeps loaded models alive between pipeline runs. The app closes the real mic
/// whenever no app listens to the virtual mic, so without this every Raycast
/// dictation or call start would reload VoxLock (~0.9 s on an M1 Pro) and lose
/// the first words. Only one Processor runs at a time; it checks the models out
/// while it runs and checks them back in when it stops. (Promostrat fork.)
final class ModelCache {
    /// VoxLock needs several threads to run in real time: on an M1 Pro, one
    /// thread takes 140% of real time at 40 ms, four take about 60%.
    static let voiceThreads = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    /// The gate models are small: one thread each, on the processing thread itself.
    static let gateThreads = 1

    /// The loaded models a Processor takes while it runs.
    struct Models {
        var noise: StreamingDenoiser?
        var voice: StreamingDenoiser?
        var vad: LiveSpeechDetector?
        var speaker: SpeakerEmbedder?
    }

    /// Guards everything below; also signals the end of a preload.
    private let lock = NSCondition()
    private var models = Models()
    private var preloading = false
    /// A preload asked for while another was loading; runs when that one finishes.
    private var preloadAgain: (() -> Void)?
    /// His voice as the gates see it, for the last training sample used. The voice profile
    /// itself is also cached on disk (`VoiceProfileStore`); building it takes seconds.
    private var reference: (key: [Float], value: VoiceGate.Reference)?

    /// The app's own plain threads, recorded at launch before any model loads.
    /// Threads that appear later at normal priority are ONNX Runtime workers
    /// (audio I/O threads are realtime and are skipped).
    private static var baselineThreads: [UInt64] = {
        var ids = [UInt64](repeating: 0, count: 512)
        let n = vi_threads_snapshot(&ids, ids.count)
        return Array(ids.prefix(n))
    }()

    /// Call once at launch, before any model loads.
    static func recordBaselineThreads() { _ = baselineThreads }

    /// Raises inference worker threads to the processing thread's priority band
    /// (user-interactive, 46 instead of 31), so a busy Mac doesn't starve them.
    /// ONNX Runtime starts some workers lazily, so this runs after loading and
    /// again once audio is flowing. Returns how many threads were raised.
    @discardableResult
    static func raiseWorkerThreads() -> Int {
        var ids = baselineThreads
        return Int(vi_threads_boost_new(&ids, ids.count, 15))
    }

    /// "priority x count" for the app's plain threads, to check the raise worked.
    static func describeThreads() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        vi_threads_describe(&buf, buf.count)
        return String(cString: buf)
    }

    static func makeBoosted<T>(_ name: String, _ make: () -> T?) -> T? {
        let started = Date()
        let model = make()
        let raised = raiseWorkerThreads()
        Diag.note("\(name) model \(model == nil ? "FAILED to load" : "loaded") in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(raised) worker threads raised")
        return model
    }

    static func loadVoice(_ m: ModelFiles) -> StreamingDenoiser? {
        makeBoosted("voice") {
            StreamingDenoiser.voiceIsolator(enrollModel: m.voxEnroll, chunkModel: m.voxChunk, threads: voiceThreads)
        }
    }

    static func loadNoise(_ m: ModelFiles) -> StreamingDenoiser? {
        makeBoosted("noise") { StreamingDenoiser.noiseSuppressor(model: m.noise) }
    }

    static func loadSpeechDetector(_ m: ModelFiles) -> LiveSpeechDetector? {
        guard let url = m.vad else { return nil }
        return makeBoosted("speech detector") { LiveSpeechDetector(model: url) }
    }

    static func loadSpeaker(_ m: ModelFiles) -> SpeakerEmbedder? {
        guard let url = m.speaker else { return nil }
        return makeBoosted("voice matcher") { SpeakerEmbedder(model: url, threads: gateThreads) }
    }

    /// Frees the loaded models (the app calls this after an hour unused).
    func purge() {
        lock.lock()
        let had = models.noise != nil || models.voice != nil || models.vad != nil || models.speaker != nil
        models = Models()
        reference = nil
        lock.unlock()
        if had { Diag.note("models unloaded after 1 h unused") }
    }

    /// Takes the loaded models. If a preload is still loading, waits for it (up to 10 s)
    /// rather than loading the same model a second time alongside it.
    func checkout() -> Models {
        lock.lock()
        defer { lock.unlock() }
        if preloading {
            let started = Date()
            let deadline = started.addingTimeInterval(10)
            while preloading, lock.wait(until: deadline) {}
            Diag.note("waited \(Int(Date().timeIntervalSince(started) * 1000)) ms for models loading at launch")
        }
        let taken = models
        models = Models()
        return taken
    }

    func checkin(_ m: Models) {
        m.noise?.reset()
        m.voice?.reset()
        m.vad?.reset()
        lock.lock()
        if models.noise == nil { models.noise = m.noise }
        if models.voice == nil { models.voice = m.voice }
        if models.vad == nil { models.vad = m.vad }
        if models.speaker == nil { models.speaker = m.speaker }
        lock.unlock()
    }

    /// His voice as the gates see it. Never builds a voice profile here (this runs on the
    /// processing thread and in the preload): on a miss it starts a background check and
    /// returns `.notReady`; `onReady` runs (on the build queue) once the check is done.
    func gateReference(sample: [Float], speaker: Bool, models files: ModelFiles?,
                       onReady: (() -> Void)?) -> Result<VoiceGate.Reference, VoiceProfile.Failure> {
        lock.lock()
        if let r = reference, r.key == sample, r.value.voice != nil || !speaker {
            lock.unlock()
            return .success(r.value)
        }
        lock.unlock()
        let started = Date()
        let lookup: (() -> Result<VoiceProfile, VoiceProfile.Failure>)? = speaker
            ? { VoiceProfileStore.known(for: sample) ?? .failure(.notReady) } : nil
        let result = VoiceGate.reference(sample48k: sample, voiceProfile: lookup)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if case .failure(.notReady) = result {
            Diag.note("voice gate waiting: the voice training check is running in the background")
            VoiceProfileStore.ensure(sample: sample, speakerModel: files?.speaker, vadModel: files?.vad) { _ in onReady?() }
            return result
        }
        switch result {
        case let .success(ref):
            let voice = ref.voice.map { String(format: ", speaker threshold %.2f (recognises you %@, median %.2f)", $0.threshold, $0.quality.rawValue, $0.matchMedian) } ?? ""
            Diag.note("voice gate reference ready in \(ms) ms\(String(format: ", training speech level %.1f dBFS", ref.speechLevelDB))\(voice)")
            lock.lock()
            reference = (sample, ref)
            lock.unlock()
        case let .failure(f):
            Diag.note("voice gate reference FAILED in \(ms) ms: \(f.message)")
        }
        return result
    }

    /// Loads the models the chosen setup needs in the background, if they aren't loaded
    /// yet; with `voiceSample`, also prepares the gates' view of his voice.
    func preload(models files: ModelFiles?, noise wantNoise: Bool, voice wantVoice: Bool,
                 gate wantGate: Bool, speaker wantSpeaker: Bool, voiceSample: [Float]?) {
        guard let files, wantNoise || wantVoice || wantGate else { return }
        lock.lock()
        let needNoise = wantNoise && models.noise == nil
        let needVoice = wantVoice && models.voice == nil
        let needVAD = wantGate && models.vad == nil
        let needSpeaker = wantGate && wantSpeaker && models.speaker == nil
        let needRef = wantGate && voiceSample != nil && reference?.key != voiceSample
        let needed = needNoise || needVoice || needVAD || needSpeaker || needRef
        let start = needed && !preloading
        if start { preloading = true }
        if needed, !start {
            // Ask again once the current preload is done (it may already cover this).
            preloadAgain = { [weak self] in
                self?.preload(models: files, noise: wantNoise, voice: wantVoice,
                              gate: wantGate, speaker: wantSpeaker, voiceSample: voiceSample)
            }
        }
        lock.unlock()
        guard start else { return }
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            var loaded = Models()
            if needNoise { loaded.noise = Self.loadNoise(files) }
            if needVoice { loaded.voice = Self.loadVoice(files) }
            if needVAD { loaded.vad = Self.loadSpeechDetector(files) }
            if needSpeaker { loaded.speaker = Self.loadSpeaker(files) }
            if needRef, let sample = voiceSample {
                _ = gateReference(sample: sample, speaker: wantSpeaker, models: files, onReady: nil)
            }
            checkin(loaded)
            lock.lock()
            preloading = false
            let again = preloadAgain
            preloadAgain = nil
            lock.broadcast()
            lock.unlock()
            again?()
        }
    }
}

/// Runs the AI models on a dedicated thread between the two realtime callbacks:
/// mic ring (device rate) -> 48 kHz -> [DPDFNet] -> ["Only my voice": VoxLock and/or a
/// voice gate, see IsolationStage] -> out ring.
final class Processor {
    static let rate = 48000

    struct Stats {
        var load: Double = 0         // processing time / audio time
        // Session totals, for the diagnostics log.
        var chunks = 0
        var loadSum = 0.0
        var maxChunkLoad = 0.0
        var slowChunks = 0           // chunks that took longer than real time
        var firstAudioMs: Int?       // start of processing to first audio out
        var modelError: String?
        /// Set while "Only my voice" is switched on but not working (any mode).
        var voiceFilterDown = false
        /// Gate modes: share of this session's output the gate let through.
        var gateOpenFraction: Double?
        /// Gate modes: what the gate is doing right now (panel readout); nil otherwise.
        var voiceMatch: VoiceGate.LiveMatch?
    }

    private let io: UnsafeMutablePointer<vi_io>
    private let inputRate: Double
    private let models: ModelFiles?
    private let cache: ModelCache

    private let lock = NSLock()
    private var options = ProcessingOptions()
    private var optionsVersion = 0
    private var voiceSample: [Float]?    // 48 kHz
    private var voiceSampleVersion = 0
    /// Bumped when a background voice training check finishes, so the gate is rebuilt.
    private var profileReadyVersion = 0
    private var running = false
    private var thread: Thread?
    private let done = DispatchSemaphore(value: 0)

    private var stats = Stats()

    // Enrollment capture.
    private var captureTarget = 0
    private var captureBuffer: [Float] = []
    private var captureCompletion: (([Float]) -> Void)?
    private var captureProgress: ((Double) -> Void)?

    // Raw mic audio of the session that just ended, for the replay report
    // (Promostrat fork). Handed over when the thread stops; see takeRawAudio().
    private var sessionRaw: [Float] = []

    init(io: UnsafeMutablePointer<vi_io>, inputRate: Double, models: ModelFiles?, cache: ModelCache) {
        self.io = io
        self.inputRate = inputRate
        self.models = models
        self.cache = cache
    }

    func update(options newValue: ProcessingOptions) {
        lock.lock()
        if newValue != options {
            options = newValue
            optionsVersion += 1
        }
        lock.unlock()
    }

    func update(voiceSample: [Float]?) {
        lock.lock()
        self.voiceSample = voiceSample
        voiceSampleVersion += 1
        lock.unlock()
    }

    /// A background voice training check finished: rebuild the gate on the next pass.
    private func voiceProfileReady() {
        lock.lock()
        profileReadyVersion += 1
        lock.unlock()
    }

    func currentStats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }

    /// Records `seconds` of the (noise-reduced) mic signal for voice enrollment.
    func capture(seconds: Double, progress: @escaping (Double) -> Void, completion: @escaping ([Float]) -> Void) {
        lock.lock()
        captureTarget = Int(seconds * Double(Self.rate))
        captureBuffer = []
        captureBuffer.reserveCapacity(captureTarget)
        captureProgress = progress
        captureCompletion = completion
        lock.unlock()
    }

    /// The session's raw mic audio (48 kHz mono, newest 120 s, before any
    /// processing or gain). Call after stop(); returns it once, then empties.
    func takeRawAudio() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let raw = sessionRaw
        sessionRaw = []
        return raw
    }

    func cancelCapture() {
        lock.lock()
        captureTarget = 0
        captureBuffer = []
        captureCompletion = nil
        captureProgress = nil
        lock.unlock()
    }

    private var startedAt = DispatchTime.now()

    func start() {
        lock.lock()
        startedAt = DispatchTime.now()
        running = true
        lock.unlock()
        let t = Thread { [weak self] in self?.run() }
        t.name = "VoiceIsolator.Processor"
        t.qualityOfService = .userInteractive
        t.stackSize = 4 << 20
        thread = t
        t.start()
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning, thread != nil {
            done.wait()
        }
        thread = nil
    }

    // MARK: - Processing thread

    private func run() {
        defer { done.signal() }

        let inResampler: StreamResampler? =
            inputRate == Double(Self.rate) ? nil : StreamResampler(from: inputRate, to: Double(Self.rate))

        var held = cache.checkout()
        defer { cache.checkin(held) }
        // "Only my voice" processing for the current mode, rebuilt when the mode, the
        // models or the voice sample change. nil while it can't work (see isolationError).
        var stage: IsolationStage?
        var isolationError: String?

        var opts = ProcessingOptions()
        var seenOptions = -1
        var seenVoice = -1
        var seenProfile = 0
        var voiceSampleSet = false   // VoxLock holds the current sample

        let readCapacity = 16384
        var readBuffer = [Float](repeating: 0, count: readCapacity)
        var pending: [Float] = []
        pending.reserveCapacity(Self.rate)
        var loadEMA = 0.0
        var sessionChunks = 0, sessionSlow = 0
        var sessionLoadSum = 0.0, sessionMaxLoad = 0.0
        var firstAudioMs: Int?
        var chunksDone = 0
        // Gate share of time open, over the whole session (across mode changes).
        var gateOut = 0, gateOpen = 0
        func tallyGate() {
            if let g = stage?.gate {
                gateOut += g.samplesOut
                gateOpen += g.samplesOpen
            }
        }
        // Raw tap for the replay report: the newest 2 minutes of this session,
        // handed over when the thread stops (before stop() returns).
        var rawTap = RawRing(capacity: RawCaptureStore.maxSamples)
        defer {
            let raw = rawTap.ordered()
            lock.lock()
            sessionRaw = raw
            lock.unlock()
        }

        while true {
            lock.lock()
            let keepGoing = running
            let o = options
            let ov = optionsVersion
            let vs = voiceSample
            let vv = voiceSampleVersion
            let pv = profileReadyVersion
            lock.unlock()
            if !keepGoing { break }

            // Apply option or voice changes. Models are loaded lazily, once.
            if ov != seenOptions || vv != seenVoice || pv != seenProfile {
                if o.chunkMs != opts.chunkMs || seenOptions == -1 {
                    applyPacing(chunkMs: o.chunkMs)
                }
                var error: String?
                if o.enabled, o.removeNoise, held.noise == nil, let m = models {
                    held.noise = ModelCache.loadNoise(m)
                    if held.noise == nil { error = "Noise model could not be loaded." }
                }
                if o.removeNoise != opts.removeNoise { held.noise?.reset() }

                let isolating = o.enabled && o.onlyMyVoice
                let rebuild = isolating && (stage == nil || vv != seenVoice || pv != seenProfile || o.isolation != opts.isolation
                                            || !opts.enabled || !opts.onlyMyVoice)
                if !isolating || rebuild {
                    tallyGate()
                    stage = nil
                    isolationError = nil
                }
                if vv != seenVoice { voiceSampleSet = false }
                if rebuild {
                    let mode = o.isolation
                    var voice: StreamingDenoiser?
                    if mode.usesVoiceFilter {
                        if held.voice == nil, let m = models { held.voice = ModelCache.loadVoice(m) }
                        if let v = held.voice {
                            if !voiceSampleSet, let vs { voiceSampleSet = v.setVoiceSample(vs, sampleRate: Self.rate) }
                            if voiceSampleSet {
                                v.reset()
                                voice = v
                            } else if vs != nil {
                                isolationError = "Your voice sample could not be loaded, so other voices are NOT being removed. Retrain your voice."
                            }
                        } else {
                            isolationError = "The voice model could not be loaded, so other voices are NOT being removed."
                        }
                    }
                    var gate: VoiceGate?
                    if let kind = mode.gateKind, isolationError == nil {
                        if held.vad == nil, let m = models { held.vad = ModelCache.loadSpeechDetector(m) }
                        if kind == .speaker, held.speaker == nil, let m = models { held.speaker = ModelCache.loadSpeaker(m) }
                        let embedder = kind == .speaker ? held.speaker : nil
                        if kind == .speaker, held.vad == nil || held.speaker == nil {
                            isolationError = "The speech models could not be loaded, so other voices are NOT being removed. Reinstall the app."
                        } else if let vs {
                            switch cache.gateReference(sample: vs, speaker: kind == .speaker, models: models,
                                                       onReady: { [weak self] in self?.voiceProfileReady() }) {
                            case let .success(ref):
                                gate = VoiceGate(kind: kind, reference: ref, detector: held.vad, embedder: embedder)
                                if gate == nil {
                                    isolationError = "The voice gate could not start, so other voices are NOT being removed."
                                } else if held.vad == nil {
                                    // Still gating on level, but say so: the install is incomplete.
                                    isolationError = "The speech detector could not be loaded, so the level gate also lets loud noises through. Reinstall the app."
                                }
                            case .failure(.notReady):
                                isolationError = "Checking your voice training on this mic (a few seconds). Other voices are NOT being removed until it's done."
                            case let .failure(f):
                                isolationError = "Your voice training could not be used (\(f.message)) Other voices are NOT being removed."
                            }
                        }
                    }
                    if gate != nil || !mode.usesVoiceFilter || voice != nil {
                        stage = IsolationStage(mode: mode, gate: gate, voice: voice)
                    }
                    if stage == nil, isolationError == nil, vs != nil {
                        isolationError = "\"Only my voice\" could not start, so other voices are NOT being removed."
                    }
                    Diag.note("only my voice: \(mode.title) \(stage == nil ? "NOT running" : "ready")")
                }
                opts = o
                seenOptions = ov
                seenVoice = vv
                seenProfile = pv
                lock.lock()
                stats.modelError = error ?? (isolating ? isolationError : nil)
                stats.voiceFilterDown = isolating && stage == nil
                lock.unlock()
            }

            _ = vi_io_wait(io, 20)

            let n = vi_ring_read(io.pointee.in_ring, &readBuffer, readCapacity)
            if n == 0 { continue }

            let raw = Array(readBuffer[0..<n])
            if let inResampler {
                pending.append(contentsOf: inResampler.process(raw))
            } else {
                pending.append(contentsOf: raw)
            }

            let chunk = opts.chunkMs * Self.rate / 1000
            while pending.count >= chunk {
                let block = Array(pending[0..<chunk])
                pending.removeFirst(chunk)
                // Raw 48 kHz block, before any processing or gain. Voice
                // training audio is never collected for the replay report.
                lock.lock()
                let enrolling = captureTarget > 0
                lock.unlock()
                if !enrolling { rawTap.append(block) }

                let started = DispatchTime.now().uptimeNanoseconds
                var out = block

                if opts.enabled {
                    if opts.removeNoise, let noise = held.noise {
                        out = noise.process(out, sampleRate: Self.rate)
                    }
                    // Training audio is taken before any gate or filter.
                    feedCapture(out)
                    if opts.onlyMyVoice, let stage, !out.isEmpty {
                        out = stage.process(out)
                    }
                    if opts.outputGainDB != 0 {
                        let g = powf(10, opts.outputGainDB / 20)
                        for i in out.indices { out[i] = max(-1, min(1, out[i] * g)) }
                    }
                } else {
                    feedCapture(out)
                }

                if !out.isEmpty {
                    _ = out.withUnsafeBufferPointer { vi_ring_write(io.pointee.out_ring, $0.baseAddress, $0.count) }
                    if firstAudioMs == nil {
                        firstAudioMs = Int((DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000)
                    }
                }

                chunksDone += 1
                if chunksDone == 10 || chunksDone == 100 {
                    let raised = ModelCache.raiseWorkerThreads()
                    if raised > 0 { Diag.note("raised \(raised) more worker threads") }
                    if chunksDone == 100 { Diag.note("thread priorities: \(ModelCache.describeThreads())") }
                }

                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                let load = elapsed / (Double(chunk) / Double(Self.rate))
                loadEMA = loadEMA * 0.9 + load * 0.1
                sessionChunks += 1
                sessionLoadSum += load
                sessionMaxLoad = max(sessionMaxLoad, load)
                if load > 1 { sessionSlow += 1 }
            }

            let gate = stage?.gate
            let gOut = gateOut + (gate?.samplesOut ?? 0)
            let gOpen = gateOpen + (gate?.samplesOpen ?? 0)
            lock.lock()
            stats.load = loadEMA
            stats.chunks = sessionChunks
            stats.loadSum = sessionLoadSum
            stats.maxChunkLoad = sessionMaxLoad
            stats.slowChunks = sessionSlow
            stats.firstAudioMs = firstAudioMs
            stats.gateOpenFraction = gOut > 0 ? Double(gOpen) / Double(gOut) : nil
            stats.voiceMatch = opts.enabled && opts.onlyMyVoice ? gate?.liveMatch : nil
            lock.unlock()
        }
    }

    private func applyPacing(chunkMs: Int) {
        let chunk = UInt32(chunkMs * Self.rate / 1000)
        let tenMs = UInt32(Self.rate / 100)
        // Fork: 40 ms more cushion than upstream (prime and target), so a short
        // CPU spike on a busy Mac doesn't empty the virtual mic. Dictation
        // doesn't notice the extra delay.
        let cushion = tenMs * 5
        io.pointee.prime_samples = chunk + cushion
        io.pointee.target_samples = chunk * 2 + cushion
        io.pointee.max_samples = chunk * 2 + cushion + tenMs * 11
    }

    private func feedCapture(_ samples: [Float]) {
        lock.lock()
        guard captureTarget > 0, !samples.isEmpty else {
            lock.unlock()
            return
        }
        let need = captureTarget - captureBuffer.count
        captureBuffer.append(contentsOf: samples.prefix(need))
        let progress = Double(captureBuffer.count) / Double(captureTarget)
        let progressHandler = captureProgress
        var finished: ([Float], ([Float]) -> Void)?
        if captureBuffer.count >= captureTarget, let completion = captureCompletion {
            finished = (captureBuffer, completion)
            captureTarget = 0
            captureBuffer = []
            captureCompletion = nil
            captureProgress = nil
        }
        lock.unlock()

        DispatchQueue.main.async {
            progressHandler?(min(1, progress))
            if let finished {
                finished.1(finished.0)
            }
        }
    }
}

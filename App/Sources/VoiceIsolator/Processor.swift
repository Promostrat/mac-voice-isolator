import CAudioIO
import Foundation

/// What the processing thread should do. Copied under a lock by the thread.
struct ProcessingOptions: Equatable {
    var enabled = true          // false = plain pass-through
    var removeNoise = true      // DPDFNet
    var onlyMyVoice = false     // VoxLock, needs a voice sample
    var chunkMs = 40
    var outputGainDB: Float = 0
}

/// Model files shipped inside the app bundle.
struct ModelFiles {
    let noise: URL
    let voxEnroll: URL
    let voxChunk: URL

    static func inBundle() -> ModelFiles? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Models") else { return nil }
        let files = ModelFiles(
            noise: base.appendingPathComponent("dpdfnet2_48khz_hr.onnx"),
            voxEnroll: base.appendingPathComponent("voxlock/enroll.onnx"),
            voxChunk: base.appendingPathComponent("voxlock/chunk_int8.onnx"))
        let fm = FileManager.default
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

    private let lock = NSLock()
    private var noise: StreamingDenoiser?
    private var voice: StreamingDenoiser?
    private var preloading = false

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

    static func makeBoosted(_ name: String, _ make: () -> StreamingDenoiser?) -> StreamingDenoiser? {
        let started = Date()
        let model = make()
        let raised = raiseWorkerThreads()
        Diag.note("\(name) model \(model == nil ? "FAILED to load" : "loaded") in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(raised) worker threads raised")
        return model
    }

    /// Frees the loaded models (the app calls this after an hour unused).
    func purge() {
        lock.lock()
        let had = noise != nil || voice != nil
        noise = nil
        voice = nil
        lock.unlock()
        if had { Diag.note("models unloaded after 1 h unused") }
    }

    func checkout() -> (noise: StreamingDenoiser?, voice: StreamingDenoiser?) {
        lock.lock()
        defer { lock.unlock() }
        let taken = (noise, voice)
        noise = nil
        voice = nil
        return taken
    }

    func checkin(noise: StreamingDenoiser?, voice: StreamingDenoiser?) {
        noise?.reset()
        voice?.reset()
        lock.lock()
        if self.noise == nil { self.noise = noise }
        if self.voice == nil { self.voice = voice }
        lock.unlock()
    }

    /// Loads the wanted models in the background if they aren't loaded yet.
    func preload(models: ModelFiles?, noise wantNoise: Bool, voice wantVoice: Bool) {
        guard let models, wantNoise || wantVoice else { return }
        lock.lock()
        let needNoise = wantNoise && noise == nil
        let needVoice = wantVoice && voice == nil
        let start = (needNoise || needVoice) && !preloading
        if start { preloading = true }
        lock.unlock()
        guard start else { return }
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let n = needNoise ? Self.makeBoosted("noise") { StreamingDenoiser.noiseSuppressor(model: models.noise) } : nil
            let v = needVoice ? Self.makeBoosted("voice") {
                StreamingDenoiser.voiceIsolator(
                    enrollModel: models.voxEnroll, chunkModel: models.voxChunk, threads: Self.voiceThreads)
            } : nil
            checkin(noise: n, voice: v)
            lock.lock()
            preloading = false
            lock.unlock()
        }
    }
}

/// Runs the AI models on a dedicated thread between the two realtime callbacks:
/// mic ring (device rate) -> 48 kHz -> [DPDFNet] -> [VoxLock -> 48 kHz] -> out ring.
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
        /// Set while the voice filter is switched on but not filtering.
        var voiceFilterDown = false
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
        var upsampler: StreamResampler?

        let cached = cache.checkout()
        var noise: StreamingDenoiser? = cached.noise
        var voice: StreamingDenoiser? = cached.voice
        defer { cache.checkin(noise: noise, voice: voice) }
        var voiceReady = false
        var voiceError: String?
        if let v = voice {
            upsampler = StreamResampler(from: Double(v.modelSampleRate), to: Double(Self.rate))
        }

        var opts = ProcessingOptions()
        var seenOptions = -1
        var seenVoice = -1

        let readCapacity = 16384
        var readBuffer = [Float](repeating: 0, count: readCapacity)
        var pending: [Float] = []
        pending.reserveCapacity(Self.rate)
        var loadEMA = 0.0
        var sessionChunks = 0, sessionSlow = 0
        var sessionLoadSum = 0.0, sessionMaxLoad = 0.0
        var firstAudioMs: Int?
        var chunksDone = 0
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
            lock.unlock()
            if !keepGoing { break }

            // Apply option or voice changes. Models are loaded lazily, once.
            if ov != seenOptions || vv != seenVoice {
                if o.chunkMs != opts.chunkMs || seenOptions == -1 {
                    applyPacing(chunkMs: o.chunkMs)
                }
                var error: String?
                if o.enabled, o.removeNoise, noise == nil {
                    if let m = models, let d = ModelCache.makeBoosted("noise", { StreamingDenoiser.noiseSuppressor(model: m.noise) }) {
                        noise = d
                    } else {
                        error = "Noise model could not be loaded."
                    }
                }
                if o.enabled, o.onlyMyVoice, voice == nil {
                    if let m = models,
                       let d = ModelCache.makeBoosted("voice", {
                           StreamingDenoiser.voiceIsolator(
                               enrollModel: m.voxEnroll, chunkModel: m.voxChunk, threads: ModelCache.voiceThreads)
                       }) {
                        voice = d
                        upsampler = StreamResampler(from: Double(d.modelSampleRate), to: Double(Self.rate))
                        seenVoice = -1 // force sample upload below
                    } else {
                        voiceError = "The voice model could not be loaded, so other voices are NOT being removed."
                    }
                }
                if vv != seenVoice, let v = voice {
                    if let vs, v.setVoiceSample(vs, sampleRate: Self.rate) {
                        voiceReady = true
                        voiceError = nil
                    } else {
                        voiceReady = false
                        if vs != nil {
                            voiceError = "Your voice sample could not be loaded, so other voices are NOT being removed. Retrain your voice."
                        }
                    }
                    upsampler?.reset()
                }
                if o.removeNoise != opts.removeNoise { noise?.reset() }
                if o.onlyMyVoice != opts.onlyMyVoice, voiceReady {
                    voice?.reset()
                    upsampler?.reset()
                }
                opts = o
                seenOptions = ov
                seenVoice = vv
                lock.lock()
                stats.modelError = error ?? (o.enabled && o.onlyMyVoice ? voiceError : nil)
                stats.voiceFilterDown = o.enabled && o.onlyMyVoice && !voiceReady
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
                    if opts.removeNoise, let noise {
                        out = noise.process(out, sampleRate: Self.rate)
                    }
                    feedCapture(out)
                    if opts.onlyMyVoice, voiceReady, let voice, let upsampler, !out.isEmpty {
                        let isolated = voice.process(out, sampleRate: Self.rate)
                        out = isolated.isEmpty ? [] : upsampler.process(isolated)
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

            lock.lock()
            stats.load = loadEMA
            stats.chunks = sessionChunks
            stats.loadSum = sessionLoadSum
            stats.maxChunkLoad = sessionMaxLoad
            stats.slowChunks = sessionSlow
            stats.firstAudioMs = firstAudioMs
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

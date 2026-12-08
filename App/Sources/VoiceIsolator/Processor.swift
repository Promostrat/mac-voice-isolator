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

/// Runs the AI models on a dedicated thread between the two realtime callbacks:
/// mic ring (device rate) -> 48 kHz -> [DPDFNet] -> [VoxLock -> 48 kHz] -> out ring.
final class Processor {
    static let rate = 48000

    struct Stats {
        var load: Double = 0         // processing time / audio time
        var modelError: String?
    }

    private let io: UnsafeMutablePointer<vi_io>
    private let inputRate: Double
    private let models: ModelFiles?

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

    init(io: UnsafeMutablePointer<vi_io>, inputRate: Double, models: ModelFiles?) {
        self.io = io
        self.inputRate = inputRate
        self.models = models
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

    func cancelCapture() {
        lock.lock()
        captureTarget = 0
        captureBuffer = []
        captureCompletion = nil
        captureProgress = nil
        lock.unlock()
    }

    func start() {
        lock.lock()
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

        var noise: StreamingDenoiser?
        var voice: StreamingDenoiser?
        var voiceReady = false

        var opts = ProcessingOptions()
        var seenOptions = -1
        var seenVoice = -1

        let readCapacity = 16384
        var readBuffer = [Float](repeating: 0, count: readCapacity)
        var pending: [Float] = []
        pending.reserveCapacity(Self.rate)
        var loadEMA = 0.0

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
                    if let m = models, let d = StreamingDenoiser.noiseSuppressor(model: m.noise) {
                        noise = d
                    } else {
                        error = "Noise model could not be loaded."
                    }
                }
                if o.enabled, o.onlyMyVoice, voice == nil {
                    if let m = models,
                       let d = StreamingDenoiser.voiceIsolator(
                           enrollModel: m.voxEnroll, chunkModel: m.voxChunk, threads: o.chunkMs < 40 ? 2 : 1) {
                        voice = d
                        upsampler = StreamResampler(from: Double(d.modelSampleRate), to: Double(Self.rate))
                        seenVoice = -1 // force sample upload below
                    } else {
                        error = "Voice model could not be loaded."
                    }
                }
                if vv != seenVoice, let v = voice {
                    if let vs, v.setVoiceSample(vs, sampleRate: Self.rate) {
                        voiceReady = true
                    } else {
                        voiceReady = false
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
                stats.modelError = error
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
                }

                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                let load = elapsed / (Double(chunk) / Double(Self.rate))
                loadEMA = loadEMA * 0.9 + load * 0.1
            }

            lock.lock()
            stats.load = loadEMA
            lock.unlock()
        }
    }

    private func applyPacing(chunkMs: Int) {
        let chunk = UInt32(chunkMs * Self.rate / 1000)
        let tenMs = UInt32(Self.rate / 100)
        io.pointee.prime_samples = chunk + tenMs
        io.pointee.target_samples = chunk * 2 + tenMs
        io.pointee.max_samples = chunk * 2 + tenMs * 12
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

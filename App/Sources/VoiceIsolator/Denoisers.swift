import AVFoundation
import CSherpaOnnx
import Foundation

/// Thin Swift wrapper over sherpa-onnx's streaming speech denoiser. The same API
/// drives both models the app uses:
///   - DPDFNet (48 kHz): removes background noise.
///   - VoxLock (16 kHz): keeps one enrolled voice and removes other voices.
/// Not thread-safe: create and use each instance on one thread.
final class StreamingDenoiser {
    private let handle: OpaquePointer
    let modelSampleRate: Int

    private init?(configure: (inout SherpaOnnxOnlineSpeechDenoiserConfig, inout [UnsafeMutablePointer<CChar>]) -> Void) {
        var config = SherpaOnnxOnlineSpeechDenoiserConfig()
        var owned: [UnsafeMutablePointer<CChar>] = []
        defer { owned.forEach { free($0) } }

        func dup(_ s: String) -> UnsafeMutablePointer<CChar> {
            let p = strdup(s)!
            owned.append(p)
            return p
        }
        config.model.num_threads = 1
        config.model.debug = 0
        config.model.provider = UnsafePointer(dup("cpu"))
        configure(&config, &owned)

        guard let h = SherpaOnnxCreateOnlineSpeechDenoiser(&config) else { return nil }
        handle = h
        modelSampleRate = Int(SherpaOnnxOnlineSpeechDenoiserGetSampleRate(h))
    }

    static func noiseSuppressor(model: URL, attenuationLimitDB: Float = 0) -> StreamingDenoiser? {
        StreamingDenoiser { config, owned in
            let p = strdup(model.path)!
            owned.append(p)
            config.model.dpdfnet.model = UnsafePointer(p)
            config.model.dpdfnet.attenuation_limit_db = attenuationLimitDB
        }
    }

    static func voiceIsolator(enrollModel: URL, chunkModel: URL, threads: Int) -> StreamingDenoiser? {
        StreamingDenoiser { config, owned in
            let e = strdup(enrollModel.path)!
            let c = strdup(chunkModel.path)!
            owned.append(contentsOf: [e, c])
            config.model.num_threads = Int32(max(1, threads))
            config.model.voxlock.enroll_model = UnsafePointer(e)
            config.model.voxlock.chunk_model = UnsafePointer(c)
        }
    }

    deinit {
        SherpaOnnxDestroyOnlineSpeechDenoiser(handle)
    }

    /// Feeds one chunk. Output is at `modelSampleRate` and may be shorter or
    /// longer than the input while the model's internal buffers settle.
    func process(_ samples: [Float], sampleRate: Int) -> [Float] {
        let result = samples.withUnsafeBufferPointer { buf in
            SherpaOnnxOnlineSpeechDenoiserRun(handle, buf.baseAddress, Int32(buf.count), Int32(sampleRate))
        }
        guard let result else { return [] }
        defer { SherpaOnnxDestroyDenoisedAudio(result) }
        let n = Int(result.pointee.n)
        guard n > 0, let p = result.pointee.samples else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: n))
    }

    /// VoxLock only: the voice to keep. Needs at least 3 s of speech.
    @discardableResult
    func setVoiceSample(_ samples: [Float], sampleRate: Int) -> Bool {
        samples.withUnsafeBufferPointer { buf in
            SherpaOnnxOnlineSpeechDenoiserSetVoiceSample(
                handle, buf.baseAddress, Int32(buf.count), Int32(sampleRate)) == 0
        }
    }

    func reset() {
        SherpaOnnxOnlineSpeechDenoiserReset(handle)
    }
}

/// Streaming mono sample-rate converter that keeps its filter state between
/// calls, so consecutive chunks join without clicks.
final class StreamResampler {
    let inputRate: Double
    let outputRate: Double
    private let converter: AVAudioConverter
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat

    init?(from inputRate: Double, to outputRate: Double) {
        guard
            let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
            let outF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false),
            let conv = AVAudioConverter(from: inF, to: outF)
        else { return nil }
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.inFormat = inF
        self.outFormat = outF
        self.converter = conv
    }

    func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty,
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return [] }
        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }

        let capacity = AVAudioFrameCount(Double(samples.count) * outputRate / inputRate) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return [] }

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, outBuf.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }

    func reset() {
        converter.reset()
    }
}

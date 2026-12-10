import CSherpaOnnx
import Foundation

/// Thin Swift wrappers over the sherpa-onnx models the voice gates and the replay report use
/// (Promostrat fork):
///   - Silero VAD: finds stretches of speech (shipped in the app).
///   - WeSpeaker ResNet34: a voice "fingerprint" to tell Caleb from colleagues (shipped in the app).
///   - Parakeet TDT 0.6B v3: offline transcription, to count words that leak through
///     (optional download, scripts/fetch-replay-models.sh; the app never fetches it).
/// All three work on 16 kHz mono. Not thread-safe: create and use each on one thread.

/// Where the replay models live, and which of them are present. The speech detector and
/// the voice matcher ship inside the app (the voice gates use them live); the copies in the
/// optional download folder are only used when the app's own are missing. Parakeet is only
/// ever in the download folder.
enum ReplayModels {
    /// `~/Library/Application Support/VoiceIsolator/ReplayModels`. Settable so a test
    /// harness can point it at another (or a missing) folder.
    static var directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VoiceIsolator/ReplayModels", isDirectory: true)
    /// The app bundle's model folder. Settable for a test harness (nil = none).
    static var bundledDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("Models", isDirectory: true)

    /// The bundled copy if there is one, else the download folder's.
    private static func preferBundled(_ name: String) -> URL {
        if let b = bundledDirectory?.appendingPathComponent(name), FileManager.default.fileExists(atPath: b.path) {
            return b
        }
        return directory.appendingPathComponent(name)
    }

    static var vad: URL { preferBundled("silero_vad.onnx") }
    static var speaker: URL { preferBundled("speaker.onnx") }
    static var parakeetEncoder: URL { directory.appendingPathComponent("parakeet/encoder.int8.onnx") }
    static var parakeetDecoder: URL { directory.appendingPathComponent("parakeet/decoder.int8.onnx") }
    static var parakeetJoiner: URL { directory.appendingPathComponent("parakeet/joiner.int8.onnx") }
    static var parakeetTokens: URL { directory.appendingPathComponent("parakeet/tokens.txt") }

    static func exists(_ urls: URL...) -> Bool {
        urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }
    static var hasVAD: Bool { exists(vad) }
    static var hasSpeaker: Bool { exists(speaker) }
    static var hasParakeet: Bool { exists(parakeetEncoder, parakeetDecoder, parakeetJoiner, parakeetTokens) }
}

/// Keeps C strings alive until a model has been created from a config.
private final class CStrings {
    private var owned: [UnsafeMutablePointer<CChar>] = []
    func make(_ s: String) -> UnsafePointer<CChar> {
        let p = strdup(s)!
        owned.append(p)
        return UnsafePointer(p)
    }
    deinit { owned.forEach { free($0) } }
}

/// Silero voice activity detector, run over a whole recording at once.
final class SpeechDetector {
    static let sampleRate = 16000
    private let handle: OpaquePointer
    private let windowSize = 512

    init?(model: URL) {
        let strings = CStrings()
        var config = SherpaOnnxVadModelConfig()
        config.silero_vad.model = strings.make(model.path)
        config.silero_vad.threshold = 0.5
        // Short pauses close a segment, so a colleague answering in Caleb's pause
        // usually gets a segment of their own.
        config.silero_vad.min_silence_duration = 0.25
        config.silero_vad.min_speech_duration = 0.25
        config.silero_vad.max_speech_duration = 8
        config.silero_vad.window_size = Int32(windowSize)
        config.sample_rate = Int32(Self.sampleRate)
        config.num_threads = 1
        config.provider = strings.make("cpu")
        config.debug = 0
        // Buffer: the longest segment the detector may have to hold (seconds).
        guard let h = SherpaOnnxCreateVoiceActivityDetector(&config, 30) else { return nil }
        handle = h
    }

    deinit { SherpaOnnxDestroyVoiceActivityDetector(handle) }

    /// Speech segments as (start, count) in samples of the 16 kHz input.
    func segments(_ samples: [Float], isCancelled: () -> Bool) -> [Range<Int>]? {
        SherpaOnnxVoiceActivityDetectorReset(handle)
        var found: [Range<Int>] = []
        func drain() {
            while SherpaOnnxVoiceActivityDetectorEmpty(handle) == 0 {
                if let seg = SherpaOnnxVoiceActivityDetectorFront(handle) {
                    let start = Int(seg.pointee.start)
                    let n = Int(seg.pointee.n)
                    if start >= 0, n > 0 { found.append(start..<min(samples.count, start + n)) }
                    SherpaOnnxDestroySpeechSegment(seg)
                }
                SherpaOnnxVoiceActivityDetectorPop(handle)
            }
        }
        var i = 0
        while i < samples.count {
            if i % (Self.sampleRate * 5) < windowSize, isCancelled() { return nil }
            let n = min(windowSize, samples.count - i)
            samples.withUnsafeBufferPointer { buf in
                SherpaOnnxVoiceActivityDetectorAcceptWaveform(handle, buf.baseAddress! + i, Int32(n))
            }
            drain()
            i += n
        }
        SherpaOnnxVoiceActivityDetectorFlush(handle)
        drain()
        return found.sorted { $0.lowerBound < $1.lowerBound }
    }
}

/// Silero voice activity detector fed a few milliseconds at a time, for the voice gates:
/// says whether speech is going on right now. Tuned to react fast (0.1 s of speech to
/// start, 0.1 s of silence to stop); the gate's own hold covers word tails.
final class LiveSpeechDetector {
    static let sampleRate = 16000
    private let handle: OpaquePointer

    init?(model: URL) {
        let strings = CStrings()
        var config = SherpaOnnxVadModelConfig()
        config.silero_vad.model = strings.make(model.path)
        config.silero_vad.threshold = 0.5
        config.silero_vad.min_silence_duration = 0.1
        config.silero_vad.min_speech_duration = 0.1
        config.silero_vad.max_speech_duration = 20
        config.silero_vad.window_size = 512
        config.sample_rate = Int32(Self.sampleRate)
        config.num_threads = 1
        config.provider = strings.make("cpu")
        config.debug = 0
        guard let h = SherpaOnnxCreateVoiceActivityDetector(&config, 30) else { return nil }
        handle = h
    }

    deinit { SherpaOnnxDestroyVoiceActivityDetector(handle) }

    /// Feeds 16 kHz audio; returns whether speech is detected now. Finished segments are
    /// discarded at once (the gate doesn't use them), so memory stays flat.
    func accept(_ samples: ArraySlice<Float>) -> Bool {
        if !samples.isEmpty {
            samples.withUnsafeBufferPointer { buf in
                SherpaOnnxVoiceActivityDetectorAcceptWaveform(handle, buf.baseAddress, Int32(buf.count))
            }
        }
        if SherpaOnnxVoiceActivityDetectorEmpty(handle) == 0 { SherpaOnnxVoiceActivityDetectorClear(handle) }
        return SherpaOnnxVoiceActivityDetectorDetected(handle) != 0
    }

    func reset() { SherpaOnnxVoiceActivityDetectorReset(handle) }
}

/// Speaker embedding extractor: a fixed-length vector per stretch of speech; the
/// cosine similarity of two vectors says how alike the voices are.
final class SpeakerEmbedder {
    static let sampleRate = 16000
    private let handle: OpaquePointer

    init?(model: URL, threads: Int) {
        let strings = CStrings()
        var config = SherpaOnnxSpeakerEmbeddingExtractorConfig()
        config.model = strings.make(model.path)
        config.num_threads = Int32(max(1, threads))
        config.debug = 0
        config.provider = strings.make("cpu")
        guard let h = SherpaOnnxCreateSpeakerEmbeddingExtractor(&config) else { return nil }
        handle = h
    }

    deinit { SherpaOnnxDestroySpeakerEmbeddingExtractor(handle) }

    /// nil when the audio is too short for the model.
    func embedding(_ samples: ArraySlice<Float>) -> [Float]? {
        guard let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(handle) else { return nil }
        defer { SherpaOnnxDestroyOnlineStream(stream) }
        samples.withUnsafeBufferPointer { buf in
            SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(Self.sampleRate), buf.baseAddress, Int32(buf.count))
        }
        SherpaOnnxOnlineStreamInputFinished(stream)
        guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(handle, stream) != 0,
              let v = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(handle, stream)
        else { return nil }
        defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(v) }
        let dim = Int(SherpaOnnxSpeakerEmbeddingExtractorDim(handle))
        return Array(UnsafeBufferPointer(start: v, count: dim))
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        return dot / max(1e-9, (na * nb).squareRoot())
    }
}

/// Parakeet TDT (NeMo transducer) offline recognizer.
final class Transcriber {
    static let sampleRate = 16000
    private let handle: OpaquePointer

    /// One recognised word and when it starts, in seconds from the start of the audio passed in.
    struct Word {
        var text: String
        var time: Double
    }

    init?(threads: Int) {
        let strings = CStrings()
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = Int32(Self.sampleRate)
        config.feat_config.feature_dim = 80 // the model's own metadata overrides this
        config.model_config.transducer.encoder = strings.make(ReplayModels.parakeetEncoder.path)
        config.model_config.transducer.decoder = strings.make(ReplayModels.parakeetDecoder.path)
        config.model_config.transducer.joiner = strings.make(ReplayModels.parakeetJoiner.path)
        config.model_config.tokens = strings.make(ReplayModels.parakeetTokens.path)
        config.model_config.model_type = strings.make("nemo_transducer")
        config.model_config.num_threads = Int32(max(1, threads))
        config.model_config.provider = strings.make("cpu")
        config.model_config.debug = 0
        config.decoding_method = strings.make("greedy_search")
        guard let h = SherpaOnnxCreateOfflineRecognizer(&config) else { return nil }
        handle = h
    }

    deinit { SherpaOnnxDestroyOfflineRecognizer(handle) }

    /// Words with start times. Parakeet tokens are word pieces; a piece that starts
    /// with a space (or the SentencePiece marker "▁") starts a new word.
    func words(_ samples: ArraySlice<Float>) -> [Word] {
        guard !samples.isEmpty, let stream = SherpaOnnxCreateOfflineStream(handle) else { return [] }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        samples.withUnsafeBufferPointer { buf in
            SherpaOnnxAcceptWaveformOffline(stream, Int32(Self.sampleRate), buf.baseAddress, Int32(buf.count))
        }
        SherpaOnnxDecodeOfflineStream(handle, stream)
        guard let r = SherpaOnnxGetOfflineStreamResult(stream) else { return [] }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(r) }
        let count = Int(r.pointee.count)
        guard count > 0, let tokens = r.pointee.tokens_arr else { return [] }
        var words: [Word] = []
        for i in 0..<count {
            guard let t = tokens[i] else { continue }
            var piece = String(cString: t)
            let time = r.pointee.timestamps.map { Double($0[i]) } ?? 0
            let startsWord = piece.hasPrefix(" ") || piece.hasPrefix("▁")
            piece = piece.replacingOccurrences(of: "▁", with: " ").trimmingCharacters(in: .whitespaces)
            if startsWord || words.isEmpty {
                if !piece.isEmpty { words.append(Word(text: piece, time: time)) }
            } else {
                words[words.count - 1].text += piece
            }
        }
        return words
    }
}

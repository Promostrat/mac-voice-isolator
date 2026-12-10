import Foundation

/// Fixed-size ring that keeps the newest `capacity` samples (Promostrat fork,
/// replay report). Used on the processing thread for one session's raw mic
/// audio, so appending never shifts memory: once full it overwrites in place.
struct RawRing {
    let capacity: Int
    private var storage: [Float] = []
    private var next = 0 // where the next sample goes once the ring is full

    init(capacity: Int) {
        self.capacity = capacity
        // One reservation up front, so the audio thread never copies a growing
        // array. Large allocations are mapped lazily: short sessions only touch
        // the pages they use.
        storage.reserveCapacity(capacity)
    }

    var count: Int { storage.count }

    mutating func append(_ samples: [Float]) {
        guard capacity > 0, !samples.isEmpty else { return }
        if samples.count >= capacity {
            storage = Array(samples.suffix(capacity))
            next = 0
            return
        }
        var rest = samples[...]
        if storage.count < capacity {
            let room = capacity - storage.count
            storage.append(contentsOf: rest.prefix(room))
            rest = rest.dropFirst(room)
        }
        // Full: overwrite the oldest samples, wrapping at the end.
        while !rest.isEmpty {
            let n = min(rest.count, capacity - next)
            storage.replaceSubrange(next..<(next + n), with: rest.prefix(n))
            rest = rest.dropFirst(n)
            next = (next + n) % capacity
        }
    }

    /// The samples, oldest first.
    func ordered() -> [Float] {
        guard storage.count == capacity, next > 0 else { return storage }
        return Array(storage[next...] + storage[..<next])
    }
}

/// What the store holds: which mic the audio came from and how much there is
/// (seconds collected since the last replay report, at most 120).
struct RawCaptureInfo: Codable, Equatable {
    var micUID: String
    var micName: String
    var seconds: Double
}

/// The newest 2 minutes of raw dictation audio, kept on disk for the replay
/// report (Caleb, 10 Dec 2026). 48 kHz mono 16-bit samples, owner-only (0600),
/// under a non-obvious name in Application Support. It contains colleagues'
/// voices, so it never leaves the Mac except in a report he saves himself.
/// The mic and the amount collected live in UserDefaults ("rawCapture").
///
/// Not thread-safe on its own: the app does every read and write on `queue`
/// (hence @unchecked Sendable).
final class RawCaptureStore: @unchecked Sendable {
    static let sampleRate = 48000
    static let seconds = 120
    static let maxSamples = seconds * sampleRate

    /// The app's store, next to the diagnostics log.
    static let shared = RawCaptureStore(directory: Diag.directory, defaults: .standard, log: { Diag.note($0) })

    /// Serial queue for all store work (merges, loads, resets), off the main thread.
    let queue = DispatchQueue(label: "VoiceIsolator.RawCapture", qos: .utility)

    let fileURL: URL
    private let defaults: UserDefaults
    private let log: (String) -> Void
    private static let infoKey = "rawCapture"

    init(directory: URL, defaults: UserDefaults, log: @escaping (String) -> Void) {
        fileURL = directory.appendingPathComponent(".rc.dat")
        self.defaults = defaults
        self.log = log
    }

    // MARK: - Samples

    /// Float (-1...1) to 16-bit, clipped; NaN becomes silence.
    static func int16(_ x: Float) -> Int16 {
        guard !x.isNaN else { return 0 }
        return Int16((max(-1, min(1, x)) * 32767).rounded())
    }

    static func float(_ x: Int16) -> Float { Float(x) / 32767 }

    // MARK: - Store

    /// The stored mic and amount, or nil when nothing is collected.
    func info() -> RawCaptureInfo? {
        guard let data = defaults.data(forKey: Self.infoKey),
              let info = try? JSONDecoder().decode(RawCaptureInfo.self, from: data),
              info.seconds > 0
        else { return nil }
        return info
    }

    /// Adds one session's raw audio (48 kHz mono) and keeps the newest 2 minutes.
    /// A session on a different mic from the stored audio starts the store over.
    /// Returns what the store holds afterwards.
    @discardableResult
    func merge(_ session: [Float], micUID: String, micName: String) -> RawCaptureInfo {
        let current = info()
        guard !session.isEmpty else {
            return current ?? RawCaptureInfo(micUID: micUID, micName: micName, seconds: 0)
        }
        var samples: [Int16] = []
        if let current, current.micUID == micUID {
            samples = load()?.samples ?? []
        } else if current != nil {
            // Names only: device UIDs never go in the log.
            log("replay audio: dictation on \(micName), a different mic from the collected audio; collection started over")
        }
        let newPart = session.suffix(Self.maxSamples)
        let keepOld = min(samples.count, Self.maxSamples - newPart.count)
        samples = Array(samples.suffix(keepOld))
        samples.reserveCapacity(keepOld + newPart.count)
        samples.append(contentsOf: newPart.map(Self.int16))

        let info = RawCaptureInfo(micUID: micUID, micName: micName,
                                  seconds: Double(samples.count) / Double(Self.sampleRate))
        do {
            try writeOwnerOnly(samples)
            defaults.set(try? JSONEncoder().encode(info), forKey: Self.infoKey)
            return info
        } catch {
            // Keep the record consistent with the file: drop both.
            log("replay audio: couldn't save the collected audio (error \((error as NSError).code)); collection started over")
            reset()
            return RawCaptureInfo(micUID: micUID, micName: micName, seconds: 0)
        }
    }

    /// The stored samples (oldest first) and their info, or nil when empty or
    /// when the file doesn't match its record (then the store is cleared).
    func load() -> (samples: [Int16], info: RawCaptureInfo)? {
        guard let info = info() else { return nil }
        guard let data = try? Data(contentsOf: fileURL), data.count >= 2, data.count % 2 == 0 else {
            log("replay audio: the collected audio file is missing or damaged; collection started over")
            reset()
            return nil
        }
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        return (samples, info)
    }

    /// Deletes the audio and sets the count back to 0.
    func reset() {
        try? FileManager.default.removeItem(at: fileURL)
        defaults.removeObject(forKey: Self.infoKey)
    }

    /// Writes to a temporary file created owner-only from the start (so the
    /// audio is never readable by others, even briefly), then swaps it in.
    private func writeOwnerOnly(_ samples: [Int16]) throws {
        let tmp = fileURL.path + ".tmp"
        unlink(tmp)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var ok = true
        samples.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { ok = false; break }
                offset += n
            }
        }
        let err = errno
        close(fd)
        guard ok, rename(tmp, fileURL.path) == 0 else {
            unlink(tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ok ? errno : err))
        }
    }

    // MARK: - WAV

    /// A 48 kHz 16-bit mono PCM WAV file of `samples`.
    static func wavData(_ samples: [Int16]) -> Data {
        let dataBytes = samples.count * 2
        var d = Data(capacity: 44 + dataBytes)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)                              // PCM
        u16(1)                              // mono
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))         // bytes per second
        u16(2)                              // bytes per frame
        u16(16)                             // bits per sample
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(dataBytes))
        samples.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
}

import Foundation
import OSLog

/// Local diagnostics (Promostrat fork). Every event goes to the macOS unified log
/// and to a size-capped file in Application Support, so a few days of real use
/// can be reviewed afterwards (Settings > Diagnostics). Nothing leaves the Mac.
/// Logs name devices but never record audio, device serial numbers or UIDs.
enum Diag {
    private static let logger = Logger(subsystem: "agency.prompt-digital.VoiceIsolator", category: "audio")
    private static let queue = DispatchQueue(label: "VoiceIsolator.Diagnostics", qos: .utility)
    private static let maxBytes: UInt64 = 2_000_000 // then rotate to diagnostics.1.log (one kept)

    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceIsolator", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var currentFile: URL { directory.appendingPathComponent("diagnostics.log") }
    static var previousFile: URL { directory.appendingPathComponent("diagnostics.1.log") }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func note(_ message: String) { write("", message) }
    static func error(_ message: String) { write("ERROR ", message) }

    private static func write(_ level: String, _ message: String) {
        if level.isEmpty {
            logger.notice("\(message, privacy: .public)")
        } else {
            logger.error("\(message, privacy: .public)")
        }
        let line = "\(stamp.string(from: Date())) \(level)\(message)\n"
        queue.async {
            let fm = FileManager.default
            let url = currentFile
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64, size > maxBytes {
                try? fm.removeItem(at: previousFile)
                try? fm.moveItem(at: url, to: previousFile)
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            }
        }
    }

    /// The whole log (older file first), or only its last `lines` lines.
    static func readLog(lastLines lines: Int? = nil) -> String {
        queue.sync {} // let pending writes land
        let text = [previousFile, currentFile]
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .joined()
        guard let lines else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }
}

import AppKit
import Foundation

/// Lightweight, thread-safe file logger for macOS lifecycle and error diagnostics.
/// Writes to ~/Library/Logs/nnStream/client.log with automatic 4 MB rotation.
final class ClientLogger: @unchecked Sendable {
    static let shared = ClientLogger()

    private let queue = DispatchQueue(label: "com.nnstream.client.logger", qos: .utility)
    private let formatter: DateFormatter
    private let logDirectoryURL: URL
    let logFileURL: URL
    private let maxBytes: UInt64 = 4 * 1024 * 1024

    private init() {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.formatter = df

        let libraryLogs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        self.logDirectoryURL = libraryLogs
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("nnStream", isDirectory: true)
        self.logFileURL = logDirectoryURL.appendingPathComponent("client.log", isDirectory: false)

        queue.sync {
            ensureLogFileLocked(rotateIfLarge: true)
        }
    }

    func info(_ message: String) {
        write(level: "INFO", message: message)
    }

    func warn(_ message: String) {
        write(level: "WARN", message: message)
    }

    func error(_ message: String) {
        write(level: "ERROR", message: message)
    }

    func openLogFile() {
        queue.sync {
            ensureLogFileLocked(rotateIfLarge: false)
        }
        DispatchQueue.main.async { [url = logFileURL] in
            if !NSWorkspace.shared.open(url) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    private func write(level: String, message: String) {
        let now = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.ensureLogFileLocked(rotateIfLarge: false)
            let ts = self.formatter.string(from: now)
            let line = "[\(ts)] [\(level)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let fh = try? FileHandle(forWritingTo: self.logFileURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            }
        }
    }

    private func ensureLogFileLocked(rotateIfLarge: Bool) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: logDirectoryURL.path) {
            try? fm.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
        }
        if rotateIfLarge,
           let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64,
           size > maxBytes {
            let backupURL = logDirectoryURL.appendingPathComponent("client.log.old", isDirectory: false)
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: logFileURL, to: backupURL)
        }
        if !fm.fileExists(atPath: logFileURL.path) {
            fm.createFile(atPath: logFileURL.path, contents: nil)
        }
    }
}

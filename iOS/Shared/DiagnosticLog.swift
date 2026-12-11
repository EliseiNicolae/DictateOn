import Foundation
import os

/// A short log of what the app and the keyboard did, for testing on a real iPhone. Both append to one file in the app
/// group; the app copies it into its own Documents folder, where Xcode's device tools can read it. It never holds
/// dictated text, only lengths and states.
enum DiagnosticLog {
    private static let logger = Logger(subsystem: "com.fluidminimal.rogerthat", category: "flow")
    private static let queue = DispatchQueue(label: "com.fluidminimal.rogerthat.diagnostics")
    private static let maximumBytes = 256_000

    static var sharedFileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardLink.appGroup)?
            .appendingPathComponent("diagnostics.log")
    }

    static func note(_ message: String, from source: String) {
        self.logger.info("\(source, privacy: .public): \(message, privacy: .public)")
        let stamp = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
        let line = "\(stamp) [\(source)] \(message)\n"
        self.queue.async { self.append(line) }
    }

    /// Copies the shared log to `destination` (app only).
    static func mirror(to destination: URL) {
        self.queue.async {
            guard let source = self.sharedFileURL, let data = try? Data(contentsOf: source) else { return }
            try? data.write(to: destination, options: .atomic)
        }
    }

    private static func append(_ line: String) {
        guard let url = self.sharedFileURL, let data = line.data(using: .utf8) else { return }
        let manager = FileManager.default
        if let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
           size > self.maximumBytes,
           let existing = try? Data(contentsOf: url) {
            try? existing.suffix(self.maximumBytes / 2).write(to: url, options: .atomic)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}

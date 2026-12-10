import CryptoKit
import Foundation

/// The app's own note that this Mac has built a model for its Neural Engine.
///
/// Core ML builds a model for the Neural Engine the first time it loads it there, which can take a minute, and keeps
/// the build in the app's caches: later loads take a fraction of a second. Core ML cannot be asked whether a build is
/// there, so the note is written beside those caches when a first load has finished. Clearing the caches clears both.
nonisolated struct NeuralEngineBuildNote {
    private let file: URL
    /// What the build was made from and for. A note written for anything else does not count.
    private let build: String

    /// - Parameters:
    ///   - revision: the version of the model's files, such as their archive's checksum.
    ///   - notesDirectory: where notes are kept; nil for the app's caches.
    init(modelDirectory: URL, revision: String, notesDirectory: URL? = nil) {
        let path = modelDirectory.standardizedFileURL.path
        // A model installed again is new files in the same place, so the folder's own date is part of the build.
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let installed = (attributes?[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        self.build = [
            revision,
            path,
            String(installed),
            ProcessInfo.processInfo.operatingSystemVersionString,
        ].joined(separator: "\n")
        let pathHash = SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        self.file = (notesDirectory ?? Self.defaultDirectory)
            .appendingPathComponent("\(modelDirectory.lastPathComponent)-\(pathHash)", isDirectory: false)
    }

    var isWritten: Bool {
        (try? String(contentsOf: self.file, encoding: .utf8)) == self.build
    }

    func write() {
        try? FileManager.default.createDirectory(
            at: self.file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data(self.build.utf8).write(to: self.file, options: .atomic)
    }

    func remove() {
        try? FileManager.default.removeItem(at: self.file)
    }

    /// Core ML keeps its builds per app, in `~/Library/Caches/<bundle id>`; the notes go in the same folder.
    private static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let owner = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        return caches
            .appendingPathComponent(owner, isDirectory: true)
            .appendingPathComponent("NeuralEngineBuilds", isDirectory: true)
    }
}

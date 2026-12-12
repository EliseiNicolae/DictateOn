import FluidAudio
import Foundation
import Observation

/// Parakeet TDT v2 (English), carried inside the app. The first load on a new iPhone builds the model for its Neural
/// Engine, which can take a few minutes; later loads take seconds.
@MainActor
@Observable
final class SpeechModel {
    enum State: Equatable {
        case idle
        /// The model's loader reports no progress, so there is no fraction to show.
        case loading
        case ready
        case failed(String)
    }

    static let folderName = "parakeet-tdt-0.6b-v2-coreml"
    static let displayName = "Parakeet TDT v2"

    private(set) var state: State = .idle
    private(set) var loadSeconds: Double?
    private var manager: AsrManager?
    private var loadTask: Task<AsrManager, Error>?

    var isReady: Bool { self.state == .ready }

    func load() {
        guard self.loadTask == nil, self.manager == nil else { return }
        guard let directory = Bundle.main.url(forResource: Self.folderName, withExtension: nil) else {
            self.state = .failed("The voice model is missing from this build of the app.")
            return
        }
        self.state = .loading
        let started = Date()
        DiagnosticLog.note("model load started", from: "app")
        let task = Task.detached(priority: .userInitiated) { () -> AsrManager in
            // The library's defaults, as on the Mac: the preprocessor on the CPU, the rest on the Neural Engine.
            let models = try await AsrModels.loadLocalOnly(from: directory, version: .v2)
            let manager = AsrManager(config: .default)
            try await manager.initialize(models: models)
            return manager
        }
        self.loadTask = task
        Task {
            do {
                let manager = try await task.value
                self.manager = manager
                self.loadSeconds = Date().timeIntervalSince(started)
                self.state = .ready
                DiagnosticLog.note("model ready in \(String(format: "%.1f", self.loadSeconds ?? 0)) s", from: "app")
            } catch {
                self.loadTask = nil
                self.state = .failed(error.localizedDescription)
                DiagnosticLog.note("model failed after \(String(format: "%.1f", Date().timeIntervalSince(started))) s: \(error.localizedDescription)", from: "app")
            }
        }
    }

    /// The loaded model, waiting for the load (and starting it) when needed.
    func readyManager() async throws -> AsrManager {
        if let manager = self.manager { return manager }
        self.load()
        guard let task = self.loadTask else {
            throw ModelError.unavailable(self.failureMessage ?? "The voice model could not be loaded.")
        }
        return try await task.value
    }

    private var failureMessage: String? {
        if case let .failed(message) = self.state { return message }
        return nil
    }

    enum ModelError: LocalizedError {
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case let .unavailable(message): message
            }
        }
    }
}

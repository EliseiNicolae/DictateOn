import CoreML
import FluidAudio
import Foundation
import Observation

/// Cohere Transcribe 2 Nano, carried inside the app. The first load on a new iPhone builds the model for its Neural
/// Engine, which can take a few minutes; later loads take seconds.
@MainActor
@Observable
final class SpeechModel {
    enum State: Equatable {
        case idle
        case loading(Double)
        case ready
        case failed(String)
    }

    static let folderName = "cohere-asr-v2-nano-coreml"
    static let displayName = "Cohere Transcribe 2 Nano"

    private(set) var state: State = .idle
    private(set) var loadSeconds: Double?
    private var manager: CohereV2AsrManager?
    private var loadTask: Task<CohereV2AsrManager, Error>?

    var isReady: Bool { self.state == .ready }

    func load() {
        guard self.loadTask == nil, self.manager == nil else { return }
        guard let directory = Bundle.main.url(forResource: Self.folderName, withExtension: nil) else {
            self.state = .failed("The voice model is missing from this build of the app.")
            return
        }
        self.state = .loading(0)
        let started = Date()
        DiagnosticLog.note("model load started", from: "app")
        let task = Task.detached(priority: .userInitiated) { [weak self] () -> CohereV2AsrManager in
            let manifest = try CohereV2Manifest.load(from: directory)
            var units = try CohereV2ComputeUnits.defaults(for: manifest)
            // As on the Mac: the decoder is called once per word piece, and the CPU answers those small calls
            // faster than the Neural Engine. The encoder stays on the Neural Engine.
            units.decoder = .cpuOnly
            let manager = CohereV2AsrManager()
            try await manager.loadModels(from: directory, computeUnits: units, timing: true) { fraction in
                Task { @MainActor in
                    if case .loading = self?.state { self?.state = .loading(fraction) }
                }
            }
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
    func readyManager() async throws -> CohereV2AsrManager {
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

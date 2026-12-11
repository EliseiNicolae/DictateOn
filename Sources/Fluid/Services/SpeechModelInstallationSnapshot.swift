import Combine
import Foundation

/// UI reads immutable IDs. Only an event-triggered worker inspects downloaded files.
@MainActor
final class SpeechModelInstallationSnapshot: ObservableObject {
    static let shared = SpeechModelInstallationSnapshot()

    nonisolated enum State: Equatable, Sendable {
        case checking, ready, failed
    }

    nonisolated struct Probe: Sendable {
        nonisolated enum Kind: Sendable {
            case parakeet(ParakeetSpeechModelCatalog.Descriptor)
            case cohereV2(CohereV2SpeechModelCatalog.Descriptor)
        }

        let modelID: String
        let kind: Kind
    }

    nonisolated struct Value: Equatable, Sendable {
        let state: State
        let installedIDs: Set<String>
    }

    typealias Scanner = @Sendable ([Probe]) async throws -> Set<String>
    @Published private(set) var value = Value(state: .checking, installedIDs: [])
    var installedIDs: Set<String> { self.value.installedIDs }
    var state: State { self.value.state }
    var isChecking: Bool { self.state == .checking }
    var canUseModelActions: Bool { self.state == .ready }

    private let capture: @MainActor () -> [Probe]
    private let scanner: Scanner
    private let timeoutNanoseconds: UInt64
    private var generation: UInt64 = 0
    private var pending: (generation: UInt64, probes: [Probe])?
    private var worker: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var deadlineID: UUID?

    init(
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        capture: @escaping @MainActor () -> [Probe] = SpeechModelInstallationSnapshot.captureProbes,
        scanner: @escaping Scanner = { try await SpeechModelInstallationSnapshot.scan($0) }
    ) {
        self.timeoutNanoseconds = timeoutNanoseconds
        self.capture = capture
        self.scanner = scanner
    }

    func isInstalled(modelID: String) -> Bool { self.installedIDs.contains(modelID) }

    /// Keep at most one worker and one latest request. Byte-progress callbacks never call this.
    func refresh() {
        self.generation &+= 1
        self.pending = (self.generation, self.capture())
        self.value = Value(state: .checking, installedIDs: self.value.installedIDs)
        if self.deadline == nil {
            let id = UUID()
            self.deadlineID = id
            self.deadline = Task { [weak self, timeoutNanoseconds] in
                do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
                guard !Task.isCancelled, let self, self.deadlineID == id, self.state == .checking else { return }
                self.cancel()
            }
        }
        self.startWorkerIfNeeded()
    }

    /// A slow/unavailable volume has a visible bounded exit. A canceled worker must
    /// actually drain before a replacement starts, even when filesystem IO cannot cancel.
    func cancel() {
        self.generation &+= 1
        self.pending = nil
        self.worker?.cancel()
        self.deadline?.cancel()
        self.deadline = nil
        self.deadlineID = nil
        self.value = Value(state: .failed, installedIDs: [])
    }

    private func startWorkerIfNeeded() {
        guard self.worker == nil, self.pending != nil else { return }
        self.worker = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, let request = self.pending {
                self.pending = nil
                do {
                    let installed = try await self.scanner(request.probes)
                    guard !Task.isCancelled, request.generation == self.generation else { continue }
                    self.value = Value(state: .ready, installedIDs: installed)
                    self.finishDeadline()
                } catch {
                    guard !Task.isCancelled, request.generation == self.generation else { continue }
                    self.value = Value(state: .failed, installedIDs: [])
                    self.finishDeadline()
                }
            }
            self.worker = nil
            self.startWorkerIfNeeded()
        }
    }

    private func finishDeadline() {
        self.deadline?.cancel()
        self.deadline = nil
        self.deadlineID = nil
    }

    private static func captureProbes() -> [Probe] {
        SettingsStore.SpeechModel.availableModels.compactMap { model in
            if let descriptor = model.parakeetDescriptor {
                return Probe(modelID: model.id, kind: .parakeet(descriptor))
            }
            if let descriptor = model.cohereV2Descriptor {
                return Probe(modelID: model.id, kind: .cohereV2(descriptor))
            }
            return nil
        }
    }

    @concurrent static func scan(_ probes: [Probe], modelsDirectory: URL? = nil) async throws -> Set<String> {
        var installed: Set<String> = []
        let models = modelsDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
        for probe in probes {
            try Task.checkCancellation()
            let exists: Bool
            switch probe.kind {
            case let .parakeet(descriptor):
                exists = models.map { descriptor.artifactsAreComplete(at: descriptor.cacheDirectory(in: $0)) } ?? false
            case let .cohereV2(descriptor):
                exists = models.map { descriptor.artifactsAreComplete(at: descriptor.cacheDirectory(in: $0)) } ?? false
            }
            if exists { installed.insert(probe.modelID) }
        }
        try Task.checkCancellation()
        return installed
    }
}

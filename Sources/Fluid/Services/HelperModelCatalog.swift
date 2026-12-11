import Foundation
#if arch(arm64)
import CoreML
import FluidAudio
#endif

/// Small models that features load next to the speech model, pinned like the speech models.
/// Each keeps the folder FluidAudio always used, so a copy an older build downloaded stays in use.
nonisolated enum HelperModelCatalog {
    struct Descriptor: Equatable, Sendable {
        let folderName: String
        let expectedDownloadBytes: Int64
        let archiveURL: URL?
        let archiveSHA256: String
        let requiredModelNames: [String]
        let requiredFiles: [String]

        func cacheDirectory(in modelsDirectory: URL) -> URL {
            modelsDirectory.appendingPathComponent(self.folderName, isDirectory: true)
        }

        /// The files FluidAudio reads when loading; run off the main actor.
        func artifactsAreComplete(at directory: URL) -> Bool {
            guard (try? FileManager.default.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType) == .typeDirectory else {
                return false
            }
            return self.requiredModelNames.allSatisfy {
                HuggingFaceModelDownloader.artifactIsComplete(at: directory.appendingPathComponent($0, isDirectory: true), isDirectory: true)
            } && self.requiredFiles.allSatisfy {
                HuggingFaceModelDownloader.artifactIsComplete(at: directory.appendingPathComponent($0), isDirectory: false)
            }
        }
    }

    /// Silero VAD, which ends dictionary voice training when the speaker stops.
    static let sileroVAD = Descriptor(
        folderName: "silero-vad-coreml",
        expectedDownloadBytes: 1_073_664,
        archiveURL: SpeechModelDownloadSource.archiveURL("silero-vad-coreml.tar"),
        archiveSHA256: "d27a0e11773c2efe534d35c1c310b005e674026ecfeef55e801d2e2923d11859",
        requiredModelNames: ["silero-vad-unified-256ms-v6.0.0.mlmodelc"],
        requiredFiles: []
    )

    /// Parakeet CTC 110M, which boosts custom words.
    static let parakeetCTC110M = Descriptor(
        folderName: "parakeet-ctc-110m-coreml",
        expectedDownloadBytes: 102_821_888,
        archiveURL: SpeechModelDownloadSource.archiveURL("parakeet-ctc-110m-coreml.tar"),
        archiveSHA256: "9870d4c5a7ac94f8111fee7285bb74513595a590a002dd7b07c1dec71d0ba9b8",
        requiredModelNames: ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc"],
        requiredFiles: ["vocab.json", "tokenizer.json", "tokenizer_config.json"]
    )

    static let descriptors = [HelperModelCatalog.sileroVAD, HelperModelCatalog.parakeetCTC110M]

    static let maximumArchiveBytes: Int64 = 268_435_456

    static func defaultModelsDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    enum LoadError: LocalizedError {
        case noModelsDirectory

        var errorDescription: String? {
            "The models folder could not be found."
        }
    }

    /// FluidAudio used to delete a copy that failed to load and download it again; this does the same from the archive.
    @concurrent static func load<Loaded: Sendable>(
        _ descriptor: Descriptor,
        in modelsDirectory: URL?,
        transport: HelperModelArchiveDownloader.Transport?,
        _ body: @Sendable (URL) async throws -> Loaded
    ) async throws -> Loaded {
        guard let modelsDirectory = modelsDirectory ?? self.defaultModelsDirectory() else { throw LoadError.noModelsDirectory }
        let directory = try await HelperModelArchiveDownloader.ensurePresent(descriptor, in: modelsDirectory, transport: transport)
        do {
            return try await body(directory)
        } catch {
            if Task.isCancelled || error is CancellationError { throw error }
            DebugLogger.shared.warning(
                "HelperModelCatalog: \(descriptor.folderName) failed to load (\(error.localizedDescription)); installing it again",
                source: "HelperModelCatalog"
            )
            let replaced = try await HelperModelArchiveDownloader.ensurePresent(
                descriptor,
                in: modelsDirectory,
                replacingInstalled: true,
                transport: transport
            )
            return try await body(replaced)
        }
    }
}

#if arch(arm64)
extension HelperModelCatalog {
    /// Installs from the pinned archive when needed, then loads from disk only: FluidAudio never downloads.
    @concurrent static func loadVadManager(
        in modelsDirectory: URL? = nil,
        transport: HelperModelArchiveDownloader.Transport? = nil
    ) async throws -> VadManager {
        let config = VadConfig.default
        return try await self.load(self.sileroVAD, in: modelsDirectory, transport: transport) { directory in
            let configuration = MLModelConfiguration()
            configuration.computeUnits = config.computeUnits
            configuration.allowLowPrecisionAccumulationOnGPU = true
            let model = try MLModel(
                contentsOf: directory.appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true),
                configuration: configuration
            )
            return VadManager(config: config, vadModel: model)
        }
    }

    /// Same as `loadVadManager`, for the CTC models. The tokenizer is read from the same folder.
    @concurrent static func loadCtcModels(
        in modelsDirectory: URL? = nil,
        transport: HelperModelArchiveDownloader.Transport? = nil
    ) async throws -> CtcModels {
        try await self.load(self.parakeetCTC110M, in: modelsDirectory, transport: transport) { directory in
            try await CtcModels.loadDirect(from: directory, variant: .ctc110m)
        }
    }
}
#endif

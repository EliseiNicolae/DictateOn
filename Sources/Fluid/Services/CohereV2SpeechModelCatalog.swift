import CryptoKit
import Foundation

nonisolated enum CohereV2SpeechModelCatalog {
    enum Variant: String, CaseIterable {
        case nano
    }

    struct Descriptor: Equatable {
        enum InstallationRevisionError: Error { case invalidChecksum }

        let modelID: String
        let variant: Variant
        let folderName: String
        let expectedDownloadBytes: Int64
        let archiveURL: URL?
        let archiveSHA256: String?
        let manifestSHA256: String?
        let displayName: String
        let humanReadableName: String
        let languageSupport: String
        let downloadSize: String
        let cardDescription: String
        let requiredMemoryGB: Double
        let speedRating: Int
        let accuracyRating: Int
        let speedPercent: Double
        let accuracyPercent: Double
        let streamingPreviewIntervalSeconds: Double
        let minimumStreamingPreviewSeconds: Double

        var hasPinnedArchive: Bool {
            self.archiveURL != nil && self.archiveSHA256 != nil
        }

        func cacheDirectory(in modelsDirectory: URL) -> URL {
            modelsDirectory.appendingPathComponent(self.folderName, isDirectory: true)
        }

        func artifactsAreComplete(at directory: URL) -> Bool {
            let manager = FileManager.default
            guard (try? manager.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType) == .typeDirectory else {
                return false
            }
            let manifestURL = directory.appendingPathComponent("cohere_v2.json", isDirectory: false)
            guard let manifestData = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(ManifestCheck.self, from: manifestData),
                  manifest.size == self.variant.rawValue
            else {
                return false
            }
            let requiredFiles = manifest.requiredFiles
            guard !requiredFiles.isEmpty else { return false }
            return requiredFiles.allSatisfy { relative in
                let url = directory.appendingPathComponent(relative)
                return HuggingFaceModelDownloader.artifactIsComplete(
                    at: url,
                    isDirectory: relative.hasSuffix(".mlmodelc")
                )
            }
        }

        func writeInstallationRevision(at directory: URL) throws {
            guard let hash = self.archiveSHA256, hash.count == 64,
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw InstallationRevisionError.invalidChecksum }
            try Data(hash.utf8).write(
                to: directory.appendingPathComponent(CohereV2SpeechModelCatalog.installationRevisionFileName),
                options: .withoutOverwriting
            )
        }

        func installedManifestSHA256(at directory: URL) -> String? {
            let file = directory.appendingPathComponent("manifest.json")
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue,
                  size > 0, size <= 1_048_576,
                  let input = try? FileHandle(forReadingFrom: file)
            else { return nil }
            defer { try? input.close() }
            guard let data = try? input.read(upToCount: 1_048_577), data.count == size else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    static let installationRevisionFileName = ".fluidvoice-archive-sha256"

    private struct ManifestCheck: Decodable {
        struct ModelFile: Decodable { let file: String }
        struct Files: Decodable {
            let encoder: ModelFile?
            let encoderPieces: [ModelFile]
            let subsampler: ModelFile?
            let cpuSubsampler: ModelFile?
            let timingHeads: ModelFile
            let crossKV: ModelFile
            let decoderStep: ModelFile?
            let decoderVerify: ModelFile?

            enum CodingKeys: String, CodingKey {
                case encoder
                case encoderPieces = "encoder_pieces"
                case subsampler
                case cpuSubsampler = "cpu_subsampler"
                case timingHeads = "timing_heads"
                case crossKV = "cross_kv"
                case decoderStep = "decoder_step"
                case decoderVerify = "decoder_verify"
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.encoder = try container.decodeIfPresent(ModelFile.self, forKey: .encoder)
                self.encoderPieces = try container.decodeIfPresent([ModelFile].self, forKey: .encoderPieces) ?? []
                self.subsampler = try container.decodeIfPresent(ModelFile.self, forKey: .subsampler)
                self.cpuSubsampler = try container.decodeIfPresent(ModelFile.self, forKey: .cpuSubsampler)
                self.timingHeads = try container.decode(ModelFile.self, forKey: .timingHeads)
                self.crossKV = try container.decode(ModelFile.self, forKey: .crossKV)
                self.decoderStep = try container.decodeIfPresent(ModelFile.self, forKey: .decoderStep)
                self.decoderVerify = try container.decodeIfPresent(ModelFile.self, forKey: .decoderVerify)
            }

            var modelFiles: [String] {
                let encoders: [String]
                if !self.encoderPieces.isEmpty {
                    encoders = self.encoderPieces.map(\.file)
                } else {
                    encoders = self.encoder.map { [$0.file] } ?? []
                }
                guard !encoders.isEmpty, self.decoderStep != nil || self.decoderVerify != nil else { return [] }
                return [self.cpuSubsampler?.file, self.subsampler?.file].compactMap { $0 }
                    + encoders
                    + [self.timingHeads.file, self.crossKV.file]
                    + [self.decoderStep?.file, self.decoderVerify?.file].compactMap { $0 }
            }
        }

        struct Mel: Decodable { let filters: String }
        struct Timing: Decodable {
            let ctcVocab: String
            enum CodingKeys: String, CodingKey { case ctcVocab = "ctc_vocab" }
        }

        let size: String
        let files: Files
        let mel: Mel
        let timing: Timing
        let tokenizer: String

        var requiredFiles: [String] {
            let models = self.files.modelFiles
            guard !models.isEmpty else { return [] }
            return ["cohere_v2.json"] + models + [self.tokenizer, "tokenizer_config.json", self.timing.ctcVocab, self.mel.filters]
        }
    }

    static let nano = Descriptor(
        modelID: "cohere-v2-nano",
        variant: .nano,
        folderName: "cohere-asr-v2-nano-coreml",
        expectedDownloadBytes: 402_995_200,
        archiveURL: URL(string: "https://models.fluidvoice.com/cohere/v2/cohere-asr-v2-nano-coreml.tar"),
        archiveSHA256: "035235ff44cb9bf84428615c3f1a836b62dd7458eff810bb499cce273963b8e3",
        manifestSHA256: nil,
        displayName: "Cohere Transcribe 2 Nano",
        humanReadableName: "Cohere Transcribe 2 Nano",
        languageSupport: "English Only",
        downloadSize: "~384.3 MiB",
        cardDescription: "Compact, fast English dictation on Apple Silicon with live preview.",
        requiredMemoryGB: 4.0,
        speedRating: 5,
        accuracyRating: 5,
        speedPercent: 0.96,
        accuracyPercent: 0.95,
        streamingPreviewIntervalSeconds: 0.8,
        minimumStreamingPreviewSeconds: 0.8
    )

    static let descriptors = [
        CohereV2SpeechModelCatalog.nano,
    ]

    static func descriptor(forModelID modelID: String) -> Descriptor? {
        self.descriptors.first { $0.modelID == modelID }
    }

    static func descriptor(for variant: Variant) -> Descriptor {
        switch variant {
        case .nano: self.nano
        }
    }

    static func defaultModelsDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    static func defaultCacheDirectory(for descriptor: Descriptor) -> URL? {
        self.defaultModelsDirectory().map { descriptor.cacheDirectory(in: $0) }
    }

    static let maximumArchiveBytes: Int64 = 3_221_225_472

    /// The model knows 14 languages; this build always asks it for English.
    static let languageCode = "en"
}

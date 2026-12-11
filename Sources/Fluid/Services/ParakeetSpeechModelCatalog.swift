import Foundation

/// Immutable metadata shared by model selection, cache ownership and ASR routing.
/// Resolving a descriptor performs no hardware, network or filesystem queries.
nonisolated enum ParakeetSpeechModelCatalog {
    enum Variant: String, CaseIterable, Sendable {
        case v2, v3
    }

    struct PerformanceRatings: Equatable, Sendable {
        let speedRating: Int
        let accuracyRating: Int
        let speedPercent: Double
        let accuracyPercent: Double
    }

    struct Descriptor: Equatable, Sendable {
        let modelID: String
        let variant: Variant
        let folderName: String
        let expectedDownloadBytes: Int64
        let archiveURL: URL?
        let archiveSHA256: String?
        let requiredModelNames: [String]
        let vocabularyFile: String
        let displayName: String
        let humanReadableName: String
        let languageSupport: String
        let supportedLanguageCodes: [String]
        let downloadSize: String
        let cardDescription: String
        let performanceRatings: PerformanceRatings?

        var isEnglishOnly: Bool { self.supportedLanguageCodes == ["en"] }

        var creditLine: String {
            "Built on NVIDIA Parakeet."
        }

        /// Dictionary profiles are keyed by model family; these keys are persisted, so they never change.
        var pronunciationModelKey: String {
            switch self.variant {
            case .v2: "parakeet-v2"
            case .v3: "parakeet-v3"
            }
        }

        /// The caller supplies its existing cache root; appending a folder does no IO.
        func cacheDirectory(in modelsDirectory: URL) -> URL {
            modelsDirectory.appendingPathComponent(self.folderName, isDirectory: true)
        }

        /// Explicit filesystem validation for download/preparation work. This is
        /// separate from descriptor lookup; callers should run it off the main actor.
        func artifactsAreComplete(at directory: URL) -> Bool {
            guard HuggingFaceModelDownloader.artifactIsComplete(
                at: directory.appendingPathComponent(self.vocabularyFile), isDirectory: false
            ) else { return false }
            return self.requiredModelNames.allSatisfy { name in
                HuggingFaceModelDownloader.artifactIsComplete(
                    at: directory.appendingPathComponent(name, isDirectory: true), isDirectory: true
                )
            }
        }
    }

    static let standardModelNames = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc"]

    static let v2 = Descriptor(
        modelID: "parakeet-tdt-v2",
        variant: .v2,
        folderName: "parakeet-tdt-0.6b-v2-coreml",
        expectedDownloadBytes: 464_438_272,
        archiveURL: SpeechModelDownloadSource.archiveURL("parakeet-tdt-0.6b-v2-coreml.tar"),
        archiveSHA256: "307486cda2bec58f29e2c7a049e87dab12713c0721a0a7ae71772818eb976a54",
        requiredModelNames: ParakeetSpeechModelCatalog.standardModelNames,
        vocabularyFile: "parakeet_vocab.json",
        displayName: "Parakeet TDT v2 (English Only)",
        humanReadableName: "Blazing Fast - English",
        languageSupport: "English Only (Higher Accuracy)",
        supportedLanguageCodes: ["en"],
        downloadSize: "~464 MB",
        cardDescription: "Optimized for English accuracy and fastest transcription.",
        performanceRatings: .init(speedRating: 5, accuracyRating: 5, speedPercent: 0.99, accuracyPercent: 0.96)
    )
    static let v3 = Descriptor(
        modelID: "parakeet-tdt",
        variant: .v3,
        folderName: "parakeet-tdt-0.6b-v3-coreml",
        expectedDownloadBytes: 483_280_896,
        archiveURL: SpeechModelDownloadSource.archiveURL("parakeet-tdt-0.6b-v3-coreml.tar"),
        archiveSHA256: "cc5627b9556198683a1de4ead0de08d5f1e3fffaaed17bf68838ea8ac576e86e",
        requiredModelNames: ParakeetSpeechModelCatalog.standardModelNames,
        vocabularyFile: "parakeet_vocab.json",
        displayName: "Parakeet TDT v3 (Multilingual)",
        humanReadableName: "Blazing Fast - Multilingual",
        languageSupport: "25 Languages",
        supportedLanguageCodes: [
            "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
            "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk",
        ],
        downloadSize: "~483 MB",
        cardDescription: "Fast multilingual transcription. Supports Bulgarian, Croatian, Czech, Danish, " +
            "Dutch, English, Estonian, Finnish, French, German, Greek, Hungarian, Italian, " +
            "Latvian, Lithuanian, Maltese, Polish, Portuguese, Romanian, Russian, Slovak, " +
            "Slovenian, Spanish, Swedish, and Ukrainian.",
        performanceRatings: .init(speedRating: 5, accuracyRating: 5, speedPercent: 0.99, accuracyPercent: 0.92)
    )

    static let descriptors = [ParakeetSpeechModelCatalog.v2, ParakeetSpeechModelCatalog.v3]

    /// Dictionary sharing is separate from the exact identity used to load model files.
    static func sharesPronunciationFamily(_ source: String, with target: String) -> Bool {
        self.isParakeetPronunciationKey(source) && self.isParakeetPronunciationKey(target)
    }

    private static func isParakeetPronunciationKey(_ key: String) -> Bool {
        key == "parakeet-v2" || key == "parakeet-v3"
    }

    static func descriptor(forModelID modelID: String) -> Descriptor? {
        self.descriptors.first { $0.modelID == modelID }
    }

    static func descriptor(forPronunciationModelKey modelKey: String) -> Descriptor? {
        self.descriptors.first { $0.pronunciationModelKey == modelKey }
    }

    static func descriptor(for variant: Variant) -> Descriptor {
        switch variant {
        case .v2: self.v2
        case .v3: self.v3
        }
    }
}

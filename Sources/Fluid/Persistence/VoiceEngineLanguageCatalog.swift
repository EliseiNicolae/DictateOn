import Foundation

struct VoiceEngineLanguage: Identifiable, Equatable {
    let id: String
    let displayName: String
    let aliases: [String]
    let isPopular: Bool

    var popularDisplayName: String {
        self.id == "zh" ? "Mandarin" : self.displayName
    }
}

struct VoiceEngineLanguageRoute: Identifiable, Equatable {
    enum LanguageBinding: Equatable {
        case automatic
        case cohere(SettingsStore.CohereLanguage)

        var id: String {
            switch self {
            case .automatic:
                return "auto"
            case let .cohere(language):
                return "cohere-\(language.rawValue)"
            }
        }
    }

    let language: VoiceEngineLanguage
    let model: SettingsStore.SpeechModel
    let binding: LanguageBinding

    var id: String {
        "\(self.language.id)-\(self.model.rawValue)-\(self.binding.id)"
    }

    var badgeText: String? {
        switch self.model {
        case .parakeetTDT, .parakeetTDTv2:
            return "Optimized for Roger That"
        case .cohereV2Nano:
            return nil
        }
    }
}

enum VoiceEngineLanguageCatalog {
    static func allLanguages(
        availableModels: [SettingsStore.SpeechModel] = SettingsStore.SpeechModel.availableModels
    ) -> [VoiceEngineLanguage] {
        self.languageDefinitions.filter { language in
            !Self.routes(for: language, availableModels: availableModels).isEmpty
        }
    }

    static func popularLanguages(
        availableModels: [SettingsStore.SpeechModel] = SettingsStore.SpeechModel.availableModels
    ) -> [VoiceEngineLanguage] {
        self.allLanguages(availableModels: availableModels).filter(\.isPopular)
    }

    static func searchableLanguages(
        query: String,
        availableModels: [SettingsStore.SpeechModel] = SettingsStore.SpeechModel.availableModels
    ) -> [VoiceEngineLanguage] {
        let languages = Self.allLanguages(availableModels: availableModels)
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedQuery.isEmpty else { return languages }

        return languages.filter { language in
            language.displayName.lowercased().contains(normalizedQuery) ||
                language.id.lowercased().contains(normalizedQuery) ||
                language.aliases.contains { $0.lowercased().contains(normalizedQuery) }
        }
    }

    static func language(
        id: String,
        availableModels: [SettingsStore.SpeechModel] = SettingsStore.SpeechModel.availableModels
    ) -> VoiceEngineLanguage? {
        self.allLanguages(availableModels: availableModels).first { $0.id == id }
    }

    static func routes(
        for language: VoiceEngineLanguage,
        availableModels: [SettingsStore.SpeechModel] = SettingsStore.SpeechModel.availableModels
    ) -> [VoiceEngineLanguageRoute] {
        self.routeCandidates(for: language).filter { route in
            availableModels.contains(route.model)
        }
    }

    static func routes(
        forLanguageID languageID: String,
        availableModels: [SettingsStore.SpeechModel] = SettingsStore.SpeechModel.availableModels
    ) -> [VoiceEngineLanguageRoute] {
        guard let language = Self.language(id: languageID, availableModels: availableModels) else {
            return []
        }
        return Self.routes(for: language, availableModels: availableModels)
    }

    static func apply(_ route: VoiceEngineLanguageRoute, to settings: SettingsStore = .shared) {
        settings.onboardingSelectedLanguageID = route.language.id
        settings.selectedSpeechModel = route.model

        switch route.binding {
        case .automatic:
            break
        case let .cohere(language):
            settings.selectedCohereLanguage = language
        }
    }

    private static func routeCandidates(for language: VoiceEngineLanguage) -> [VoiceEngineLanguageRoute] {
        var routes: [VoiceEngineLanguageRoute] = []

        if language.id == "en" {
            routes.append(Self.route(language, .parakeetTDTv2, .automatic))
            routes.append(Self.route(language, .cohereV2Nano, .cohere(.english)))
        }

        if Self.parakeetV3LanguageIDs.contains(language.id) {
            routes.append(Self.route(language, .parakeetTDT, .automatic))
        }

        if language.id != "en", let cohereLanguage = Self.cohereLanguage(for: language.id) {
            routes.append(Self.route(language, .cohereV2Nano, .cohere(cohereLanguage)))
        }

        return routes
    }

    private static func route(
        _ language: VoiceEngineLanguage,
        _ model: SettingsStore.SpeechModel,
        _ binding: VoiceEngineLanguageRoute.LanguageBinding
    ) -> VoiceEngineLanguageRoute {
        VoiceEngineLanguageRoute(language: language, model: model, binding: binding)
    }

    private static func cohereLanguage(for languageID: String) -> SettingsStore.CohereLanguage? {
        self.cohereLanguageMap[languageID]
    }

    private static let popularLanguageIDs: Set<String> = [
        "en",
        "es",
        "fr",
        "de",
        "pt",
        "it",
        "ja",
        "ko",
        "zh",
        "hi",
        "ar",
    ]

    nonisolated static let parakeetV3LanguageIDs = Set(ParakeetSpeechModelCatalog.v3.supportedLanguageCodes)

    private static let cohereLanguageMap: [String: SettingsStore.CohereLanguage] = [
        "ar": .arabic,
        "de": .german,
        "el": .greek,
        "en": .english,
        "es": .spanish,
        "fr": .french,
        "it": .italian,
        "ja": .japanese,
        "ko": .korean,
        "nl": .dutch,
        "pl": .polish,
        "pt": .portuguese,
        "vi": .vietnamese,
        "zh": .mandarinChinese,
    ]

    private static let languageDefinitions: [VoiceEngineLanguage] = [
        Self.language("ar", "Arabic", aliases: ["Arab"]),
        Self.language("bg", "Bulgarian"),
        Self.language("cs", "Czech"),
        Self.language("da", "Danish"),
        Self.language("de", "German", aliases: ["Deutsch"]),
        Self.language("el", "Greek"),
        Self.language("en", "English"),
        Self.language("es", "Spanish", aliases: ["Castilian"]),
        Self.language("et", "Estonian"),
        Self.language("fi", "Finnish"),
        Self.language("fr", "French"),
        Self.language("hr", "Croatian"),
        Self.language("hu", "Hungarian"),
        Self.language("it", "Italian"),
        Self.language("ja", "Japanese"),
        Self.language("ko", "Korean"),
        Self.language("lt", "Lithuanian"),
        Self.language("lv", "Latvian"),
        Self.language("mt", "Maltese"),
        Self.language("nl", "Dutch"),
        Self.language("pl", "Polish"),
        Self.language("pt", "Portuguese"),
        Self.language("ro", "Romanian", aliases: ["Moldavian", "Moldovan"]),
        Self.language("ru", "Russian"),
        Self.language("sk", "Slovak"),
        Self.language("sl", "Slovenian"),
        Self.language("sv", "Swedish"),
        Self.language("uk", "Ukrainian"),
        Self.language("vi", "Vietnamese"),
        Self.language("zh", "Mandarin Chinese", aliases: ["Chinese", "Mandarin"]),
    ]

    private static func language(
        _ id: String,
        _ displayName: String,
        aliases: [String] = []
    ) -> VoiceEngineLanguage {
        VoiceEngineLanguage(
            id: id,
            displayName: displayName,
            aliases: aliases,
            isPopular: self.popularLanguageIDs.contains(id)
        )
    }
}

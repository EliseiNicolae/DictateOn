import Combine
import Foundation
import ZeppelinEmbed

/// The sections a search result can belong to, in the order groups are shown.
nonisolated enum AppSearchKind: CaseIterable, Sendable {
    case transcripts, dictionary, vocabulary, punctuation, settings

    var title: String {
        switch self {
        case .transcripts: "Transcripts"
        case .dictionary: "Dictionary"
        case .vocabulary: "Vocabulary"
        case .punctuation: "Punctuation"
        case .settings: "Settings"
        }
    }
}

nonisolated struct AppSearchHit: Identifiable, Equatable, Sendable {
    /// What to open when the row is chosen.
    enum Target: Hashable, Sendable {
        case transcript(UUID)
        case dictionaryEntry(UUID)
        case vocabulary(String)
        case punctuation(UUID)
        case settings(SettingsSearchTarget)
    }

    let kind: AppSearchKind
    let target: Target
    let title: String
    let snippet: AttributedString
    let date: Date?

    var id: Target {
        self.target
    }
}

nonisolated struct AppSearchGroup: Identifiable, Equatable, Sendable {
    let kind: AppSearchKind
    let hits: [AppSearchHit]

    var id: AppSearchKind {
        self.kind
    }
}

/// Turns the sidebar query into grouped results.
///
/// Transcripts are asked of the Zeppelin index; the short lists are matched
/// in memory. Groups are the ranking: a BM25 score from one namespace means nothing
/// next to one from another, so hits are never merged across kinds.
@MainActor
final class AppSearchService: ObservableObject {
    static let shared = AppSearchService(
        prepareIndex: { try await SearchIndexCoordinator.shared.prepareForSearch() }
    )

    /// Hits fetched per indexed kind. The UI shows a few and offers the rest.
    static let limit = 50
    static let debounce: Duration = .milliseconds(80)

    @Published var query = "" {
        didSet {
            if self.query != oldValue {
                self.schedule()
            }
        }
    }

    @Published private(set) var groups: [AppSearchGroup] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchError: String?

    private let index: SearchIndex
    private let prepareIndex: @MainActor () async throws -> Void
    private let retryPreparation: @MainActor () -> Void
    private let performSearch: (@MainActor (String) async -> [AppSearchGroup])?
    private let readVocabulary: @Sendable () async throws -> [ParakeetVocabularyStore.VocabularyConfig.Term]
    private var task: Task<Void, Never>?
    private var token: ZeppelinCancellationToken?
    private var tokenID: UUID?
    private var vocabularySubscription: AnyCancellable?
    private var vocabularyTerms: [ParakeetVocabularyStore.VocabularyConfig.Term] = []
    private var hasVocabularySnapshot = false
    private var vocabularyGeneration: UInt64 = 0
    private var stopped = false

    init(
        index: SearchIndex = .shared,
        prepareIndex: @escaping @MainActor () async throws -> Void = {},
        retryPreparation: @escaping @MainActor () -> Void = {},
        performSearch: (@MainActor (String) async -> [AppSearchGroup])? = nil,
        readVocabulary: @escaping @Sendable () async throws -> [ParakeetVocabularyStore.VocabularyConfig.Term] = {
            try await ParakeetVocabularyStore.readSearchTerms()
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.index = index
        self.prepareIndex = prepareIndex
        self.retryPreparation = retryPreparation
        self.performSearch = performSearch
        self.readVocabulary = readVocabulary
        self.vocabularySubscription = notificationCenter.publisher(for: .parakeetVocabularyDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.vocabularyGeneration &+= 1
                self.vocabularyTerms = []
                self.hasVocabularySnapshot = false
                self.refresh()
            }
    }

    /// Re-runs the current query. Called when the index changes under it.
    func refresh() {
        self.schedule()
    }

    /// Explicit retries may reload failed sources. Ordinary keystrokes never do.
    func retry() {
        guard !self.stopped else { return }
        self.retryPreparation()
        self.schedule()
    }

    func stop() {
        self.stopped = true
        self.task?.cancel()
        self.task = nil
        if let token = self.token { Task { try? await token.cancel() } }
        self.token = nil
        self.tokenID = nil
        self.groups = []
        self.isSearching = false
        self.searchError = nil
    }

    private func schedule() {
        guard !self.stopped else { return }
        self.task?.cancel()
        if let token = self.token {
            self.token = nil
            self.tokenID = nil
            Task { try? await token.cancel() }
        }
        let query = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            self.groups = []
            self.isSearching = false
            self.searchError = nil
            return
        }
        self.groups = []
        self.isSearching = true
        self.searchError = nil
        self.task = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled, let self else { return }
            let groups = await self.search(query)
            // A newer keystroke cancelled this task while it was waiting on the
            // index; its answer would overwrite a fresher one.
            guard !Task.isCancelled else { return }
            self.groups = groups
            self.isSearching = false
        }
    }

    func search(_ query: String) async -> [AppSearchGroup] {
        guard !self.stopped, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        do {
            try await self.prepareIndex()
            try Task.checkCancellation()
        } catch {
            if !Task.isCancelled, self.query.trimmingCharacters(in: .whitespacesAndNewlines) == query {
                self.searchError = error is SearchIndexCoordinator.PreparationError
                    ? "Search is still getting ready. Try again shortly."
                    : "Search is unavailable right now. Try again."
            }
            return []
        }
        guard !self.stopped else { return [] }
        if let performSearch = self.performSearch { return await performSearch(query) }
        let token = try? await ZeppelinCancellationToken.create()
        guard !Task.isCancelled, !self.stopped else {
            if let token { try? await token.cancel() }
            return []
        }
        let tokenID = UUID()
        self.token = token
        self.tokenID = tokenID
        defer {
            if self.tokenID == tokenID {
                self.token = nil
                self.tokenID = nil
            }
        }

        async let transcripts = self.hits(.transcripts, query, token)
        let indexed = await [
            self.transcriptGroup(transcripts, query),
        ]
        guard !Task.isCancelled else { return [] }
        let vocabulary = await self.vocabularyGroup(query)
        let inMemory = [
            self.dictionaryGroup(query),
            vocabulary,
            self.punctuationGroup(query),
            self.settingsGroup(query),
        ]
        return (indexed + inMemory).filter { !$0.hits.isEmpty }
    }

    private func hits(
        _ kind: SearchIndexKind,
        _ query: String,
        _ token: ZeppelinCancellationToken?
    ) async -> [SearchIndex.Hit] {
        do {
            return try await self.index.query(kind, text: query, limit: Self.limit, cancellationToken: token)
        } catch {
            if !Task.isCancelled {
                DebugLogger.shared.warning("Search \(kind.rawValue) failed: \(error)", source: "AppSearch")
            }
            return []
        }
    }

    // MARK: - Indexed kinds

    /// Score first, newest breaks ties. Rows the store no longer has are dropped.
    nonisolated static func ranked<Row>(
        _ hits: [SearchIndex.Hit],
        rows: [UUID: Row],
        date: (Row) -> Date,
        hit: (Row) -> AppSearchHit
    ) -> [AppSearchHit] {
        hits
            .compactMap { found in rows[found.id].map { (score: found.score, row: $0) } }
            .sorted { lhs, rhs in
                lhs.score == rhs.score ? date(lhs.row) > date(rhs.row) : lhs.score > rhs.score
            }
            .map { hit($0.row) }
    }

    private func transcriptGroup(_ hits: [SearchIndex.Hit], _ query: String) -> AppSearchGroup {
        let wanted = Set(hits.map(\.id))
        let rows = Dictionary(FileTranscriptionHistoryStore.shared.entries.lazy.filter { wanted.contains($0.id) }.map { ($0.id, $0) }) { first, _ in first }
        return AppSearchGroup(kind: .transcripts, hits: Self.ranked(hits, rows: rows, date: \.timestamp) { entry in
            AppSearchHit(
                kind: .transcripts,
                target: .transcript(entry.id),
                title: entry.displayTitle,
                snippet: AppSearchSnippet.make(entry.text, query: query),
                date: entry.timestamp
            )
        })
    }

    // MARK: - In-memory kinds

    /// Every query word appears somewhere in the row, case-insensitively. The last
    /// word matches by prefix here for free, because `contains` does.
    nonisolated static func matches(_ query: String, _ fields: [String]) -> Bool {
        let haystack = fields.joined(separator: "\n")
        return AppSearchSnippet.words(in: query).allSatisfy {
            haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    private func dictionaryGroup(_ query: String) -> AppSearchGroup {
        let hits = SettingsStore.shared.customDictionaryEntries
            .filter { Self.matches(query, $0.triggers + [$0.replacement]) }
            .map { entry in
                AppSearchHit(
                    kind: .dictionary,
                    target: .dictionaryEntry(entry.id),
                    title: entry.replacement,
                    snippet: AppSearchSnippet.make(entry.triggers.joined(separator: ", "), query: query),
                    date: nil
                )
            }
        return AppSearchGroup(kind: .dictionary, hits: hits)
    }

    private func vocabularyGroup(_ query: String) async -> AppSearchGroup {
        let generation = self.vocabularyGeneration
        let terms: [ParakeetVocabularyStore.VocabularyConfig.Term]
        if self.hasVocabularySnapshot {
            terms = self.vocabularyTerms
        } else {
            do {
                terms = try await self.readVocabulary()
                if generation == self.vocabularyGeneration {
                    self.vocabularyTerms = terms
                    self.hasVocabularySnapshot = true
                }
            } catch {
                // A transient read failure must remain retryable on the next query.
                terms = []
            }
        }
        let hits = terms
            .filter { Self.matches(query, [$0.text] + $0.aliases) }
            .map { term in
                AppSearchHit(
                    kind: .vocabulary,
                    target: .vocabulary(term.text),
                    title: term.text,
                    snippet: AppSearchSnippet.make(term.aliases.joined(separator: ", "), query: query),
                    date: nil
                )
            }
        return AppSearchGroup(kind: .vocabulary, hits: hits)
    }

    private func punctuationGroup(_ query: String) -> AppSearchGroup {
        let hits = SettingsStore.shared.punctuationDictionaryRules
            .filter { Self.matches(query, $0.aliases + [$0.symbol]) }
            .map { rule in
                AppSearchHit(
                    kind: .punctuation,
                    target: .punctuation(rule.id),
                    title: rule.symbol,
                    snippet: AppSearchSnippet.make(rule.aliases.joined(separator: ", "), query: query),
                    date: nil
                )
            }
        return AppSearchGroup(kind: .punctuation, hits: hits)
    }

    private func settingsGroup(_ query: String) -> AppSearchGroup {
        let hits = SettingsSearchIndex.results(for: query, availability: .current).map { result in
            AppSearchHit(
                kind: .settings,
                target: .settings(result.target),
                title: SettingsSearchIndex.title(for: result.target),
                snippet: AttributedString(result.section.title),
                date: nil
            )
        }
        return AppSearchGroup(kind: .settings, hits: hits)
    }
}

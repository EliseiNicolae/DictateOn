import UIKit

/// A word in the bar above the keys.
struct Suggestion: Identifiable, Equatable {
    enum Kind: Equatable {
        /// What was typed, in quotes because a space would correct it: keeps it as it is.
        case keep
        /// What was typed, when it needs no correction.
        case typed
        /// Replaces the typed word when you type a space (the highlighted one).
        case correction
        case completion
        /// Undoes the last automatic correction.
        case revert
    }

    let id: Int
    let text: String
    let kind: Kind
}

/// Spelling help with the system spell checker: corrections typed on space, completions for the bar, the person's
/// text replacements (Settings › General › Keyboard) and contact names.
@MainActor
final class TextAssistant {
    private let checker = UITextChecker()
    private let language: String
    /// The other languages the person reads: a word valid in any of them is never corrected.
    private let otherLanguages: [String]
    private var replacements: [String: String] = [:]
    private var knownWords: Set<String> = []
    private var learnedWords: Set<String>
    private static let learnedKey = "learnedWords"

    init() {
        let available = UITextChecker.availableLanguages
        func match(_ code: String) -> String? {
            let normalized = code.replacingOccurrences(of: "-", with: "_")
            if available.contains(normalized) { return normalized }
            let prefix = String(normalized.prefix { $0 != "_" })
            return available.first { $0 == prefix || $0.hasPrefix(prefix + "_") }
        }
        let primary = match("en_US") ?? available.first ?? "en_US"
        self.language = primary
        var others: [String] = []
        for code in Locale.preferredLanguages {
            if let language = match(code), language != primary, !others.contains(language) { others.append(language) }
        }
        self.otherLanguages = others
        self.learnedWords = Set(UserDefaults.standard.stringArray(forKey: Self.learnedKey) ?? [])
        // The spell checker loads each language's dictionary on first use and answers "spelled right" until then.
        for language in [primary] + others {
            _ = self.isMisspelled("helo", in: language)
        }
        _ = self.guesses(for: "helo")
    }

    func load(_ lexicon: UILexicon) {
        for entry in lexicon.entries {
            if entry.userInput.caseInsensitiveCompare(entry.documentText) == .orderedSame {
                self.knownWords.insert(entry.documentText.lowercased())
            } else {
                self.replacements[entry.userInput.lowercased()] = entry.documentText
            }
        }
    }

    /// Remembers a word the person kept, so it is not corrected again.
    func learn(_ word: String) {
        let key = word.lowercased()
        guard !self.learnedWords.contains(key) else { return }
        self.learnedWords.insert(key)
        UserDefaults.standard.set(Array(self.learnedWords.suffix(2000)), forKey: Self.learnedKey)
    }

    /// What `word` becomes when a space is typed after it, or nil to leave it.
    func correction(for word: String) -> String? {
        let lower = word.lowercased()
        if let replacement = self.replacements[lower] { return replacement }
        guard !self.isKnown(lower) else { return nil }
        if lower == "i" { return "I" }
        if let fixed = Self.contractions[lower] { return Self.matchCase(fixed, to: word) }
        guard word.count >= 2, word.allSatisfy({ $0.isLetter || $0 == "'" }) else { return nil }
        // All capitals is usually an abbreviation.
        guard word != word.uppercased() else { return nil }
        guard self.isMisspelled(word, in: self.language) else { return nil }
        for language in self.otherLanguages where !self.isMisspelled(word, in: language) {
            return nil
        }
        guard let guess = self.guesses(for: word).first,
              Self.distance(lower, guess.lowercased()) <= (word.count <= 3 ? 1 : 2) else { return nil }
        return Self.matchCase(guess, to: word)
    }

    /// The bar for the word being typed: what was typed, the correction or completions.
    func suggestions(for word: String, revertingTo original: String?) -> [Suggestion] {
        guard !word.isEmpty else { return [] }
        if let original {
            return [Suggestion(id: 0, text: original, kind: .revert), Suggestion(id: 1, text: word, kind: .keep)]
        }
        var words: [Suggestion] = []
        if let correction = self.correction(for: word), correction != word {
            words.append(Suggestion(id: 0, text: word, kind: .keep))
            words.append(Suggestion(id: 1, text: correction, kind: .correction))
            let more = self.guesses(for: word).dropFirst().first ?? self.completions(for: word).first
            if let more, more != correction { words.append(Suggestion(id: 2, text: Self.matchCase(more, to: word), kind: .completion)) }
            return words
        }
        words.append(Suggestion(id: 0, text: word, kind: .typed))
        for (index, completion) in self.completions(for: word).prefix(2).enumerated() {
            words.append(Suggestion(id: index + 1, text: completion, kind: .completion))
        }
        return words
    }

    // MARK: -

    private func isKnown(_ lower: String) -> Bool {
        self.knownWords.contains(lower) || self.learnedWords.contains(lower) || UITextChecker.hasLearnedWord(lower)
    }

    private func isMisspelled(_ word: String, in language: String) -> Bool {
        let range = NSRange(location: 0, length: (word as NSString).length)
        return self.checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: language)
            .location != NSNotFound
    }

    private func guesses(for word: String) -> [String] {
        let range = NSRange(location: 0, length: (word as NSString).length)
        return self.checker.guesses(forWordRange: range, in: word, language: self.language) ?? []
    }

    private func completions(for word: String) -> [String] {
        guard word.count >= 2 else { return [] }
        let range = NSRange(location: 0, length: (word as NSString).length)
        let all = self.checker.completions(forPartialWordRange: range, in: word, language: self.language) ?? []
        return all.filter { $0.caseInsensitiveCompare(word) != .orderedSame }.map { Self.matchCase($0, to: word) }
    }

    private static func matchCase(_ text: String, to typed: String) -> String {
        guard let first = typed.first else { return text }
        if typed.count > 1, typed == typed.uppercased() { return text.uppercased() }
        if first.isUppercase { return text.prefix(1).uppercased() + text.dropFirst() }
        return text
    }

    /// Edits (insert, delete, change, swap two letters) to turn `a` into `b`.
    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { table[i][0] = i }
        for j in 0...b.count { table[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                table[i][j] = min(table[i - 1][j] + 1, table[i][j - 1] + 1, table[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    table[i][j] = min(table[i][j], table[i - 2][j - 2] + 1)
                }
            }
        }
        return table[a.count][b.count]
    }

    /// Missing apostrophes the spell checker would not always fix first.
    private static let contractions: [String: String] = [
        "im": "I'm", "ive": "I've", "dont": "don't", "cant": "can't", "wont": "won't", "didnt": "didn't",
        "doesnt": "doesn't", "isnt": "isn't", "wasnt": "wasn't", "arent": "aren't", "werent": "weren't",
        "couldnt": "couldn't", "shouldnt": "shouldn't", "wouldnt": "wouldn't", "havent": "haven't",
        "hasnt": "hasn't", "hadnt": "hadn't", "youre": "you're", "theyre": "they're", "thats": "that's",
        "whats": "what's", "theres": "there's", "youve": "you've", "theyve": "they've", "weve": "we've",
        "youll": "you'll", "theyll": "they'll", "itll": "it'll", "shes": "she's", "hes": "he's",
    ]
}

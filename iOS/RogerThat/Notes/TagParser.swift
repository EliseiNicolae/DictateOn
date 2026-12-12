import Foundation

/// Finds tags in dictated text: "hashtag groceries" said out loud, or "#groceries" as the model sometimes writes it.
enum TagParser {
    /// Longer tags are cut to this many characters.
    static let maximumLength = 32
    /// Punctuation a tag word can be followed by.
    private static let marks: Set<Character> = [".", ",", ";", ":", "!", "?", "…"]
    private static let sentenceEnds: Set<Character> = [".", "!", "?", "…"]
    /// Punctuation the spoken word "hashtag" can be followed by, as in "Hashtag, groceries".
    private static let triggerMarks = ["", ",", ":"]
    /// A pause written after "hashtag", as in "Hashtag. Groceries." The tag then has to end its sentence.
    private static let pauseMarks = [".", "...", "…", "–", "—"]
    /// Words that make "hashtag" a noun when they come right before it: "add a hashtag", "the hashtag".
    private static let determiners: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "my", "your", "our", "their", "his", "her", "its",
        "every", "each", "any", "some", "no", "which", "what", "whose",
    ]
    /// Words that are not a tag after "hashtag", as in "a hashtag on Instagram" or "the hashtag is popular", unless
    /// you already use them as one.
    private static let commonWords: Set<String> = [
        "a", "an", "the", "to", "on", "in", "at", "of", "for", "from", "with", "by", "as", "about", "into", "and",
        "or", "but", "so", "if", "is", "are", "was", "were", "be", "been", "has", "have", "had", "will", "would",
        "can", "could", "should", "it", "this", "that", "these", "those", "i", "you", "he", "she", "we", "they",
        "me", "my", "your", "our", "their",
    ]

    /// A tag as notes keep it: lowercase, without "#", only letters, digits, "-" and "_". Nil when nothing is left.
    static func normalize(_ raw: String) -> String? {
        let kept = raw.precomposedStringWithCanonicalMapping.lowercased().filter(Self.isTagCharacter)
        var tag = Self.trimmingJoiners(String(kept))
        tag = Self.trimmingJoiners(String(tag.prefix(Self.maximumLength)))
        return tag.isEmpty ? nil : tag
    }

    /// Takes "#word", "hashtag word" and "hash tag word" out of the text and returns the tags, in order and without
    /// repeats. When the next two or three words together make a tag in `knownTags`, the longest one wins, so
    /// "hashtag Roger That" gives "rogerthat" once that tag exists. Text without tags comes back as it was.
    static func extract(from text: String, knownTags: [String]) -> (text: String, tags: [String]) {
        let characters = Array(text)
        let words = Self.words(in: characters)
        let known = Set(knownTags.compactMap(Self.normalize))
        var tags: [String] = []
        var spans: [Range<Int>] = []
        var index = 0
        while index < words.count {
            guard let match = Self.match(at: index, in: words, known: known) else {
                index += 1
                continue
            }
            if !tags.contains(match.tag) { tags.append(match.tag) }
            spans.append(match.span)
            index = match.next
        }
        guard !spans.isEmpty else { return (text, []) }

        // From the end, so the earlier spans still point at the same characters.
        var result = characters
        for span in spans.reversed() {
            result = Self.removing(span, from: result)
        }
        return (String(result).trimmingCharacters(in: .whitespacesAndNewlines), tags)
    }

    // MARK: - Finding tags

    /// A run of characters between spaces, split into what comes before the word, the word, and what follows it.
    private struct Word {
        var range: Range<Int>
        var leading: String
        var core: String
        /// Where `core` ends in the text.
        var coreEnd: Int
        var trailing: String

        /// Only punctuation follows the word, not more letters as in "mom's".
        var isWhole: Bool {
            !self.core.isEmpty && !self.trailing.contains(where: TagParser.isTagCharacter)
        }
    }

    private static func words(in characters: [Character]) -> [Word] {
        var words: [Word] = []
        var start = 0
        while start < characters.count {
            guard !characters[start].isWhitespace else {
                start += 1
                continue
            }
            var end = start
            while end < characters.count, !characters[end].isWhitespace { end += 1 }
            var coreStart = start
            while coreStart < end, !Self.isTagCharacter(characters[coreStart]) { coreStart += 1 }
            var coreEnd = coreStart
            while coreEnd < end, Self.isTagCharacter(characters[coreEnd]) { coreEnd += 1 }
            words.append(Word(
                range: start..<end,
                leading: String(characters[start..<coreStart]),
                core: String(characters[coreStart..<coreEnd]),
                coreEnd: coreEnd,
                trailing: String(characters[coreEnd..<end])
            ))
            start = end
        }
        return words
    }

    /// The tag starting at this word, the characters to take out, and the word to look at next.
    private static func match(
        at index: Int, in words: [Word], known: Set<String>
    ) -> (tag: String, span: Range<Int>, next: Int)? {
        let first: Int
        let trigger = Self.trigger(at: index, in: words)
        if let trigger {
            first = index + trigger.length
            guard first < words.count, ["", "#"].contains(words[first].leading) else { return nil }
        } else if words[index].leading == "#", words[index].core.first?.isLetter == true {
            // Not "#1", "#4B" or "#1st".
            first = index
        } else {
            return nil
        }

        var parts: [String] = []
        for position in first..<min(first + 3, words.count) {
            let word = words[position]
            if position > first {
                // "Roger That" joins; "Roger, that" does not.
                guard word.leading.isEmpty, words[position - 1].trailing.isEmpty else { break }
            }
            guard word.isWhole else { break }
            parts.append(word.core)
        }
        guard let single = parts.first.flatMap(Self.normalize) else { return nil }

        var count = 1
        var tag = single
        for length in stride(from: parts.count, through: 2, by: -1) {
            if let joined = Self.normalize(parts[0..<length].joined()), known.contains(joined) {
                count = length
                tag = joined
                break
            }
        }
        let last = words[first + count - 1]
        if let trigger {
            // "Hashtag. Groceries." is a tag; "Hashtag. Groceries are up." is not.
            if trigger.afterPause, first + count < words.count,
               !last.trailing.contains(where: Self.sentenceEnds.contains) { return nil }
            if !known.contains(tag), Self.commonWords.contains(tag) || Self.followsDeterminer(index, in: words) {
                return nil
            }
        }
        return (tag, words[index].range.lowerBound..<last.coreEnd, first + count)
    }

    /// How many words "hashtag", "hash-tag" or "hash tag" take here, if they start at this word. Not "hashtags".
    /// After a pause, as in "Hashtag. Groceries." or "hashtag — groceries", the tag has to end its sentence.
    private static func trigger(at index: Int, in words: [Word]) -> (length: Int, afterPause: Bool)? {
        let word = words[index]
        guard word.leading.isEmpty else { return nil }
        let core = word.core.lowercased()
        let length: Int
        let trailing: String
        if core == "hashtag" || core == "hash-tag" {
            length = 1
            trailing = word.trailing
        } else if core == "hash", word.trailing.isEmpty, index + 1 < words.count,
                  words[index + 1].leading.isEmpty, words[index + 1].core.lowercased() == "tag" {
            length = 2
            trailing = words[index + 1].trailing
        } else {
            return nil
        }
        if Self.pauseMarks.contains(trailing) { return (length, true) }
        guard Self.triggerMarks.contains(trailing) else { return nil }
        if trailing.isEmpty, index + length < words.count, Self.isDash(words[index + length]) {
            return (length + 1, true)
        }
        return (length, false)
    }

    /// "a hashtag", "the hash tag": there the word is a noun, not a tag being said.
    private static func followsDeterminer(_ index: Int, in words: [Word]) -> Bool {
        guard index > 0 else { return false }
        let previous = words[index - 1]
        return previous.trailing.isEmpty && Self.determiners.contains(previous.core.lowercased())
    }

    /// A dash on its own, as in "hashtag — groceries".
    private static func isDash(_ word: Word) -> Bool {
        let text = word.leading + word.core + word.trailing
        return !text.isEmpty && text.allSatisfy { "-–—".contains($0) }
    }

    // MARK: - Taking tags out

    /// Takes out a tag phrase and tidies the spaces and punctuation around the gap.
    private static func removing(_ span: Range<Int>, from characters: [Character]) -> [Character] {
        var before = Array(characters[..<span.lowerBound])
        var after = characters[span.upperBound...]
        while let last = before.last, Self.isSpace(last) { before.removeLast() }
        // Punctuation right after the tag word, as in "hashtag groceries."
        let mark = Array(after.prefix(while: Self.marks.contains))
        after = after.dropFirst(mark.count)
        after = after.drop(while: Self.isSpace)

        guard let previous = before.last, !previous.isNewline else {
            // The tag started a paragraph: what followed it starts the paragraph now.
            return before + Self.capitalizingFirstWord(Array(after.drop(while: \.isWhitespace)))
        }
        if Self.sentenceEnds.contains(previous) {
            return before + Self.spaced(Self.capitalizingFirstWord(Array(after)))
        }
        if Self.marks.contains(previous) {
            // "eggs, hashtag groceries." ends the sentence; "Note: hashtag work, finish it" keeps the colon.
            if let end = mark.first(where: Self.sentenceEnds.contains) {
                while let last = before.last, Self.marks.contains(last) { before.removeLast() }
                before.append(end)
            } else if after.first?.isNewline ?? true {
                // Nothing follows on this line: no comma left dangling.
                while let last = before.last, [",", ";"].contains(last) { before.removeLast() }
            }
            return before + Self.spaced(Array(after))
        }
        return before + mark + Self.spaced(Array(after))
    }

    /// A space before the text, unless it is empty or starts a new line.
    private static func spaced(_ text: [Character]) -> [Character] {
        guard let first = text.first, !first.isNewline else { return text }
        return [" "] + text
    }

    /// "remember the deck" becomes "Remember the deck"; words like "iPhone" stay as they are.
    private static func capitalizingFirstWord(_ text: [Character]) -> [Character] {
        guard let first = text.first, first.isLowercase,
              !text.dropFirst().prefix(while: { !$0.isWhitespace }).contains(where: \.isUppercase) else { return text }
        var result = text
        result.replaceSubrange(0..<1, with: Array(String(first).uppercased()))
        return result
    }

    private static func isTagCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_"
    }

    private static func isSpace(_ character: Character) -> Bool {
        character.isWhitespace && !character.isNewline
    }

    private static func trimmingJoiners(_ tag: String) -> String {
        let joiners: Set<Character> = ["-", "_"]
        var tag = Substring(tag).drop(while: joiners.contains)
        while let last = tag.last, joiners.contains(last) { tag.removeLast() }
        return String(tag)
    }
}

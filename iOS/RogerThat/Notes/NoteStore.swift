import Foundation
import Observation

struct Note: Identifiable, Codable, Hashable {
    var id = UUID()
    var createdAt = Date()
    var updatedAt = Date()
    var text = ""
    /// Seconds of speech recorded into the note.
    var duration: TimeInterval = 0
    /// Lowercase, without "#". See `TagParser.normalize`.
    var tags: [String] = []

    /// The first sentence of the first line; dictated notes are often one long paragraph.
    var title: String {
        let (title, _) = self.split
        return title.isEmpty ? "New note" : title
    }

    /// Everything after the title.
    var preview: String { self.split.rest }

    private var split: (title: String, rest: String) {
        let text = self.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var end = text.firstIndex(where: \.isNewline) ?? text.endIndex
        if let sentenceEnd = text[..<end].firstIndex(where: { ".!?".contains($0) }) {
            end = text.index(after: sentenceEnd)
        }
        let title = text[..<end].trimmingCharacters(in: .whitespaces)
        let rest = text[end...].split(whereSeparator: \.isNewline).joined(separator: " ")
        return (title, rest.trimmingCharacters(in: .whitespaces))
    }

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, updatedAt, text, duration, tags
    }
}

extension Note {
    /// Notes saved before tags existed have no "tags" key.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        self.text = try container.decode(String.self, forKey: .text)
        self.duration = try container.decode(TimeInterval.self, forKey: .duration)
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
    }
}

/// Notes in a JSON file in the app's Documents folder, newest first.
@MainActor
@Observable
final class NoteStore {
    private(set) var notes: [Note] = []
    private let fileURL: URL
    private var saveTask: Task<Void, Never>?

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? URL.documentsDirectory.appendingPathComponent("notes.json")
        if let data = try? Data(contentsOf: self.fileURL),
           let notes = try? JSONDecoder().decode([Note].self, from: data) {
            self.notes = notes.sorted { $0.createdAt > $1.createdAt }
        }
    }

    func note(id: UUID) -> Note? {
        self.notes.first { $0.id == id }
    }

    /// Every tag in use, the most used first; ties go to the tag of the newest note.
    var allTags: [String] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for note in self.notes {
            for tag in note.tags {
                if counts[tag] == nil { order.append(tag) }
                counts[tag, default: 0] += 1
            }
        }
        // Notes are newest first, so a tag's place in `order` is that of its newest note.
        return order.enumerated()
            .sorted { first, second in
                let firstCount = counts[first.element, default: 0]
                let secondCount = counts[second.element, default: 0]
                return firstCount != secondCount ? firstCount > secondCount : first.offset < second.offset
            }
            .map(\.element)
    }

    func create() -> Note {
        let note = Note()
        self.notes.insert(note, at: 0)
        self.scheduleSave()
        return note
    }

    func setText(_ text: String, for id: UUID) {
        guard let index = self.notes.firstIndex(where: { $0.id == id }), self.notes[index].text != text else { return }
        self.notes[index].text = text
        self.notes[index].updatedAt = Date()
        self.scheduleSave()
    }

    /// Keeps the valid tags, normalized and without repeats, in the order given.
    func setTags(_ tags: [String], for id: UUID) {
        guard let index = self.notes.firstIndex(where: { $0.id == id }) else { return }
        var normalized: [String] = []
        for tag in tags.compactMap(TagParser.normalize) where !normalized.contains(tag) {
            normalized.append(tag)
        }
        guard self.notes[index].tags != normalized else { return }
        self.notes[index].tags = normalized
        self.notes[index].updatedAt = Date()
        self.scheduleSave()
    }

    func addTag(_ tag: String, to id: UUID) {
        guard let tag = TagParser.normalize(tag),
              let index = self.notes.firstIndex(where: { $0.id == id }),
              !self.notes[index].tags.contains(tag) else { return }
        self.notes[index].tags.append(tag)
        self.notes[index].updatedAt = Date()
        self.scheduleSave()
    }

    func removeTag(_ tag: String, from id: UUID) {
        let tag = TagParser.normalize(tag) ?? tag
        guard let index = self.notes.firstIndex(where: { $0.id == id }),
              self.notes[index].tags.contains(tag) else { return }
        self.notes[index].tags.removeAll { $0 == tag }
        self.notes[index].updatedAt = Date()
        self.scheduleSave()
    }

    func addDuration(_ seconds: TimeInterval, to id: UUID) {
        guard let index = self.notes.firstIndex(where: { $0.id == id }) else { return }
        self.notes[index].duration += seconds
        self.scheduleSave()
    }

    func delete(_ id: UUID) {
        self.notes.removeAll { $0.id == id }
        self.scheduleSave()
    }

    /// Puts a deleted note back where it was, for Undo.
    func restore(_ note: Note) {
        guard !self.notes.contains(where: { $0.id == note.id }) else { return }
        let index = self.notes.firstIndex { $0.createdAt < note.createdAt } ?? self.notes.endIndex
        self.notes.insert(note, at: index)
        self.scheduleSave()
    }

    func saveNow() {
        self.saveTask?.cancel()
        self.saveTask = nil
        guard let data = try? JSONEncoder().encode(self.notes) else { return }
        try? data.write(to: self.fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Writes a second after the last change, so live text does not write the file on every update.
    private func scheduleSave() {
        self.saveTask?.cancel()
        self.saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }
}

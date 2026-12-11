import Foundation
import Observation

struct Note: Identifiable, Codable, Hashable {
    var id = UUID()
    var createdAt = Date()
    var updatedAt = Date()
    var text = ""
    /// Seconds of speech recorded into the note.
    var duration: TimeInterval = 0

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

    func addDuration(_ seconds: TimeInterval, to id: UUID) {
        guard let index = self.notes.firstIndex(where: { $0.id == id }) else { return }
        self.notes[index].duration += seconds
        self.scheduleSave()
    }

    func delete(_ id: UUID) {
        self.notes.removeAll { $0.id == id }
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

import Combine
import Foundation

/// The most recent dictation result, kept in memory only. It backs "Paste last
/// transcription" and the copy/paste actions in the menu bar and overlay. Nothing is
/// written to disk, so it is gone when Roger That quits.
@MainActor
final class LastTranscriptionStore: ObservableObject {
    struct Transcription: Equatable, Sendable {
        let rawText: String
        let processedText: String

        /// What was delivered, falling back to the raw words when there is no processed text.
        var clipboardText: String? {
            let processed = self.processedText.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = self.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = processed.isEmpty ? raw : processed
            return text.isEmpty ? nil : text
        }
    }

    static let shared = LastTranscriptionStore()

    @Published private(set) var latest: Transcription?

    var latestClipboardText: String? {
        self.latest?.clipboardText
    }

    /// Empty results never replace the last usable transcription.
    func record(rawText: String, processedText: String) {
        guard !processedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        self.latest = Transcription(rawText: rawText, processedText: processedText)
    }
}

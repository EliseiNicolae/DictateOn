import SwiftUI

struct NoteDetailView: View {
    let noteID: UUID
    @Environment(NoteStore.self) private var notes
    @Environment(DictationEngine.self) private var engine
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsDelete = false

    var body: some View {
        if let note = self.notes.note(id: self.noteID) {
            TextEditor(text: Binding(
                get: { self.notes.note(id: self.noteID)?.text ?? "" },
                set: { self.notes.setText($0, for: self.noteID) }
            ))
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 12)
            .navigationTitle(note.createdAt.formatted(date: .abbreviated, time: .shortened))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: note.text)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            UIPasteboard.general.string = note.text
                        } label: {
                            Label("Copy text", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            self.confirmsDelete = true
                        } label: {
                            Label("Delete note", systemImage: "trash")
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    self.engine.startNote(appendingTo: self.noteID)
                } label: {
                    Label("Add more", systemImage: "mic.fill")
                        .font(.headline)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .tint(Brand.accent)
                .disabled(self.engine.phase != .idle)
                .padding(.bottom, 8)
            }
            .confirmationDialog("Delete this note?", isPresented: self.$confirmsDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    self.notes.delete(self.noteID)
                    self.dismiss()
                }
            }
        } else {
            ContentUnavailableView("This note was deleted", systemImage: "trash")
        }
    }
}

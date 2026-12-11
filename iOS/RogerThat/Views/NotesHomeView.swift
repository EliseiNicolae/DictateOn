import SwiftUI

/// The notes list: the title at the top with the settings button beside it, and a search field above the title that
/// stays hidden until you pull the list down, as in Settings and Mail.
struct NotesHomeView: View {
    @Environment(NoteStore.self) private var notes
    @Environment(DictationEngine.self) private var engine
    @State private var path: [UUID] = []
    @State private var query = ""
    @State private var showsSettings = false
    /// Starts just below the search field, which keeps it out of sight until you pull down.
    @State private var position = ScrollPosition(edge: .top)
    @FocusState private var searchFocused: Bool

    private static let searchHeight: CGFloat = 56

    private var visibleNotes: [Note] {
        let query = self.query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return self.notes.notes }
        return self.notes.notes.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack(path: self.$path) {
            GeometryReader { geometry in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        SearchField(text: self.$query, focused: self.$searchFocused)
                            .frame(height: Self.searchHeight - 10)
                            .padding(.horizontal, 16)
                            // Invisible while scrolled above the screen, so it does not show through the status bar.
                            .scrollTransition(.interactive, axis: .vertical) { field, phase in
                                field.opacity(phase == .topLeading ? 1 - min(1, abs(phase.value)) : 1)
                            }
                        self.header
                        self.content
                    }
                    // Always tall enough to scroll the search field out of sight, even with few notes.
                    .frame(minHeight: geometry.size.height + Self.searchHeight, alignment: .top)
                }
                .scrollPosition(self.$position)
                .scrollTargetBehavior(SearchReveal(height: Self.searchHeight))
                .scrollDismissesKeyboard(.immediately)
                .onAppear {
                    if self.query.isEmpty { self.position.scrollTo(y: Self.searchHeight) }
                }
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { id in
                NoteDetailView(noteID: id)
            }
            .safeAreaInset(edge: .bottom) {
                RecordButton {
                    self.engine.startNote()
                }
                .disabled(self.engine.phase != .idle)
                .padding(.bottom, 8)
            }
        }
        .fullScreenCover(isPresented: .constant(self.engine.isRecordingNote)) {
            RecordingView()
        }
        .sheet(isPresented: self.$showsSettings) {
            SettingsView()
        }
        .onChange(of: self.engine.finishedNoteID) { _, id in
            guard let id else { return }
            self.engine.finishedNoteID = nil
            if self.path.last != id { self.path = [id] }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { self.engine.problem != nil && !self.engine.showsKeyboardSession },
                set: { if !$0 { self.engine.problem = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(self.engine.problem ?? "")
        }
    }

    private var header: some View {
        HStack(alignment: .center) {
            Text("Notes")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button {
                self.showsSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var content: some View {
        if self.engine.microphoneIsOn, self.engine.phase == .idle {
            MicrophoneOnCard()
                .padding(.horizontal, 16)
        }
        if self.notes.notes.isEmpty {
            ContentUnavailableView {
                Label("No notes yet", systemImage: "waveform")
            } description: {
                Text("Tap the microphone and start talking. Roger That writes it down while you speak.")
            }
            .padding(.top, 60)
        } else if self.visibleNotes.isEmpty {
            ContentUnavailableView.search(text: self.query)
                .padding(.top, 40)
        } else {
            ForEach(self.visibleNotes) { note in
                NavigationLink(value: note.id) {
                    NoteCard(note: note)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    ShareLink(item: note.text)
                    Button(role: .destructive) {
                        self.notes.delete(note.id)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

/// A partly pulled search field settles fully shown or fully hidden, as in Settings.
private struct SearchReveal: ScrollTargetBehavior {
    let height: CGFloat

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let top = target.rect.minY
        guard top > 0, top < self.height else { return }
        target.rect.origin.y = top < self.height / 2 ? 0 : self.height
    }
}

private struct SearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search", text: self.$text)
                .focused(self.focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
            if !self.text.isEmpty {
                Button {
                    self.text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

private struct NoteCard: View {
    let note: Note

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(self.note.title)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(self.note.createdAt, format: .dateTime.day().month(.abbreviated).hour().minute())
                    if self.note.duration > 0 {
                        Text("·")
                        Text(Duration.seconds(self.note.duration), format: .time(pattern: .minuteSecond))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if !self.note.preview.isEmpty {
                    Text(self.note.preview)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 22, style: .continuous))
        .contentShape(.rect(cornerRadius: 22))
    }
}

/// Shown while the microphone stays on for the keyboard, with a way to turn it off.
private struct MicrophoneOnCard: View {
    @Environment(DictationEngine.self) private var engine

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.fill")
                .foregroundStyle(Brand.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Microphone on for the keyboard")
                    .font(.subheadline.weight(.semibold))
                if let until = self.engine.readyUntil {
                    Text("Turns off \(until, style: .relative)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Turn off") {
                self.engine.turnOffMicrophone()
            }
            .buttonStyle(.glass)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 22, style: .continuous))
    }
}

struct RecordButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: self.action) {
            Image(systemName: "mic.fill")
                .font(.system(size: 28, weight: .semibold))
                .frame(width: 76, height: 76)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.circle)
        .tint(Brand.accent)
        .accessibilityLabel("Record a note")
    }
}

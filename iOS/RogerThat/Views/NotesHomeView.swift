import SwiftUI

/// The notes list: the title with Search and Settings beside it, your tags to filter by, and the microphone at the
/// bottom right. Tapping a note opens a preview to read, edit or tag it; swiping it away deletes it, with Undo.
struct NotesHomeView: View {
    @Environment(NoteStore.self) private var notes
    @Environment(DictationEngine.self) private var engine
    @State private var query = ""
    @State private var isSearching = false
    @State private var selectedTag: String?
    @State private var sheet: HomeSheet?
    @State private var showsRecording = false
    /// From the moment the sheet appears until it is gone. SwiftUI shows one presentation at a time, so the next one
    /// waits for this.
    @State private var sheetIsUp = false
    /// The same for the recording screen.
    @State private var recordingIsUp = false
    /// The note "Add more" records into. Its preview comes back after the recording, even a discarded one.
    @State private var returnsTo: UUID?
    /// Deleted from a preview: it leaves the list once the preview is gone, so you see it go.
    @State private var deletingFromPreview: Note?
    /// The last note deleted, while Undo is offered.
    @State private var deletedNote: Note?
    @State private var undoTimer: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverIsOn
    @Namespace private var glass
    /// The microphone grows into the recording screen.
    @Namespace private var recordTransition

    private var trimmedQuery: String {
        self.query.trimmingCharacters(in: .whitespaces)
    }

    /// Notes with the selected tag whose words or tags match the search.
    private var visibleNotes: [Note] {
        let query = self.trimmedQuery
        let tagQuery = query.hasPrefix("#") ? String(query.dropFirst()) : query
        return self.notes.notes.filter { note in
            if let tag = self.selectedTag, !note.tags.contains(tag) { return false }
            guard !query.isEmpty else { return true }
            return note.text.localizedCaseInsensitiveContains(query)
                || (!tagQuery.isEmpty && note.tags.contains { $0.localizedCaseInsensitiveContains(tagQuery) })
        }
    }

    /// The visible notes by the day they were made, newest first.
    private var noteDays: [NoteDay] {
        let calendar = Calendar.current
        var days: [NoteDay] = []
        for note in self.visibleNotes {
            let day = calendar.startOfDay(for: note.createdAt)
            if days.last?.day == day {
                days[days.count - 1].notes.append(note)
            } else {
                days.append(NoteDay(day: day, notes: [note]))
            }
        }
        return days
    }

    /// Every tag in use, and the selected one even after its last note is gone, so it can be turned off.
    private var filterTags: [String] {
        let tags = self.notes.allTags
        guard let selected = self.selectedTag, !tags.contains(selected) else { return tags }
        return [selected] + tags
    }

    var body: some View {
        self.list
            .overlay {
                self.emptyState
            }
            .safeAreaBar(edge: .top) {
                // The tag chips take taps 6 points above and below what you see.
                VStack(alignment: .leading, spacing: 4) {
                    self.header
                    if !self.filterTags.isEmpty {
                        self.tagBar
                    }
                }
            }
            // A bar rather than an inset: the notes fade under the microphone as they scroll.
            .safeAreaBar(edge: .bottom) {
                self.bottomBar
            }
            .background(Color(.systemGroupedBackground))
            .sheet(item: self.$sheet, onDismiss: self.sheetDismissed) { sheet in
                self.sheetContent(sheet)
                    .onAppear { self.sheetIsUp = true }
                    // This screen cannot show an alert while a sheet is on it.
                    .modifier(ProblemAlert(isActive: true))
            }
            .fullScreenCover(isPresented: self.$showsRecording, onDismiss: self.recordingDismissed) {
                RecordingView()
                    .navigationTransition(.zoom(sourceID: "record", in: self.recordTransition))
                    .onAppear { self.recordingIsUp = true }
            }
            .onChange(of: self.engine.isRecordingNote, initial: true) { _, recording in
                if recording {
                    self.showRecording()
                } else {
                    self.showsRecording = false
                    self.openFinishedNote()
                }
            }
            .onChange(of: self.engine.finishedNoteID) {
                self.openFinishedNote()
            }
            .modifier(ProblemAlert(
                isActive: self.sheet == nil && !self.sheetIsUp && !self.showsRecording && !self.recordingIsUp
            ))
    }

    // MARK: - Parts

    /// The title with Search and Settings, or the search field while you search. The search button grows into the
    /// field, and Settings into the button that closes it.
    private var header: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                if self.isSearching {
                    SearchField(text: self.$query, focused: self.$searchFocused)
                        .glassEffectID("search", in: self.glass)
                    HeaderButton(title: "Cancel search", systemImage: "xmark", action: self.endSearch)
                        .glassEffectID("settings", in: self.glass)
                } else {
                    Text("Notes")
                        .font(.largeTitle.bold())
                        .lineLimit(1)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                        .accessibilityAddTraits(.isHeader)
                        .transition(.opacity)
                    Spacer(minLength: 0)
                    HeaderButton(title: "Search", systemImage: "magnifyingglass", action: self.startSearch)
                        .glassEffectID("search", in: self.glass)
                    HeaderButton(title: "Settings", systemImage: "gearshape") {
                        self.sheet = .settings
                    }
                    .glassEffectID("settings", in: self.glass)
                }
            }
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    /// One chip per tag; tapping one shows only its notes, tapping it again shows them all.
    private var tagBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(self.filterTags, id: \.self) { tag in
                    TagChip(tag, isSelected: self.selectedTag == tag, action: { self.toggleFilter(tag) })
                }
            }
            .padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Filter by tag")
    }

    private var list: some View {
        // One rounded group per day under a "Today", "Yesterday" or date header. The groups are drawn by their rows
        // in a plain list, not as grouped-list sections: a swiped note then slides away whole, where a grouped list
        // keeps it inside the group and cuts off its text at the group's edge.
        List {
            ForEach(self.noteDays) { day in
                DayHeader(day: day.day)
                ForEach(Array(day.notes.enumerated()), id: \.element.id) { index, note in
                    self.row(for: note, isFirst: index == 0, isLast: index == day.notes.count - 1)
                }
            }
        }
        .listStyle(.plain)
        // Rows only as tall as their content, so a group's rows touch and its header sits close to it.
        .environment(\.defaultMinListRowHeight, 0)
        // Half of the groups' 20 points is the list's margin and half the row's: the system puts a swiped row's
        // Delete button 10 points inside the row, which lines it up with the groups' right edge.
        .contentMargins(.horizontal, 10, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
    }

    private func row(for note: Note, isFirst: Bool, isLast: Bool) -> some View {
        Button {
            self.open(note.id)
        } label: {
            NoteRow(note: note, showsDivider: !isLast)
        }
        .buttonStyle(GroupRowButtonStyle(shape: GroupShape.row(isFirst: isFirst, isLast: isLast)))
        .contentShape(.contextMenuPreview, .rect(cornerRadius: GroupShape.cornerRadius))
        .groupRow()
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                self.delete(note)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            // The app's orange tint would color it otherwise.
            .tint(.red)
        }
        .contextMenu {
            ShareLink(item: note.text)
            Button(role: .destructive) {
                self.delete(note)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if self.notes.notes.isEmpty {
            ContentUnavailableView {
                Label("No notes yet", systemImage: "waveform")
            } description: {
                Text("Tap the microphone and start talking. Roger That writes it down while you speak.")
            }
        } else if self.visibleNotes.isEmpty {
            if !self.trimmedQuery.isEmpty {
                ContentUnavailableView.search(text: self.trimmedQuery)
            } else if let tag = self.selectedTag {
                ContentUnavailableView {
                    Label("No notes tagged #\(tag)", systemImage: "number")
                } description: {
                    Text("Say “hashtag \(tag)” while you record to tag a note.")
                }
            }
        }
    }

    /// Undo after a delete on the left, the microphone on the right, where the stop button shows while recording.
    private var bottomBar: some View {
        HStack(spacing: 12) {
            if self.deletedNote != nil {
                UndoToast(undo: self.undoDelete)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            Spacer(minLength: 0)
            // Out of the way while you type a search; it would sit on top of the keyboard.
            if !self.searchFocused {
                RecordButton(action: self.record)
                    .matchedTransitionSource(id: "record", in: self.recordTransition)
                    .disabled(self.engine.phase != .idle)
                    // A sheet's glass would show it as an orange glow; the preview has its own microphone.
                    .opacity(self.sheet == nil ? 1 : 0)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .animation(.snappy, value: self.searchFocused)
        .animation(.snappy, value: self.sheet == nil)
    }

    @ViewBuilder
    private func sheetContent(_ sheet: HomeSheet) -> some View {
        switch sheet {
        case .settings:
            SettingsView()
        case let .preview(id):
            NotePreviewView(
                noteID: id,
                onAddMore: {
                    // At once, like the microphone: the preview goes and the recording screen comes on its own.
                    self.engine.startNote(appendingTo: id)
                    if self.engine.isRecordingNote { self.returnsTo = id }
                },
                onDelete: { note in
                    self.deletingFromPreview = note
                    self.sheet = nil
                }
            )
        }
    }

    // MARK: - Actions

    private func startSearch() {
        withAnimation(.snappy) {
            self.isSearching = true
        }
    }

    private func endSearch() {
        self.searchFocused = false
        withAnimation(.snappy) {
            self.isSearching = false
            self.query = ""
        }
    }

    /// A new note, at once. With a tag picked, the note gets it, so it stays in the list you are looking at.
    private func record() {
        self.engine.startNote()
        guard let id = self.engine.recordingNoteID else { return }
        if let tag = self.selectedTag {
            self.notes.addTag(tag, to: id)
        }
        if self.isSearching {
            self.endSearch()
        }
    }

    private func toggleFilter(_ tag: String) {
        withAnimation(.snappy) {
            self.selectedTag = self.selectedTag == tag ? nil : tag
        }
    }

    private func open(_ id: UUID) {
        guard !self.engine.isRecordingNote else { return }
        self.searchFocused = false
        self.sheet = .preview(id)
    }

    /// Deletes at once and offers Undo for a few seconds, longer with VoiceOver.
    private func delete(_ note: Note) {
        let note = self.notes.note(id: note.id) ?? note
        withAnimation {
            self.notes.delete(note.id)
        }
        self.undoTimer?.cancel()
        withAnimation(.snappy) {
            self.deletedNote = note
        }
        AccessibilityNotification.Announcement("Note deleted. Undo is at the bottom of the screen.").post()
        let seconds = self.voiceOverIsOn ? 12.0 : 6.0
        self.undoTimer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) {
                self.deletedNote = nil
            }
        }
    }

    private func undoDelete() {
        guard let note = self.deletedNote else { return }
        self.undoTimer?.cancel()
        self.undoTimer = nil
        withAnimation(.snappy) {
            self.notes.restore(note)
            self.deletedNote = nil
        }
    }

    // MARK: - Presentations

    /// The recording screen, once no sheet is on screen. A recording can start from a widget, Siri or a link while
    /// Settings or a preview is open: that sheet goes first, and its onDismiss comes back here.
    private func showRecording() {
        guard self.engine.isRecordingNote, !self.showsRecording else { return }
        self.searchFocused = false
        if self.sheet != nil {
            self.sheet = nil
        }
        guard !self.sheetIsUp, !self.recordingIsUp else { return }
        self.showsRecording = true
    }

    /// The note a recording just finished, in a preview, once the recording screen is gone. A tag filter or search
    /// that would hide it is cleared, so the note is in the list when the preview closes.
    private func openFinishedNote() {
        guard let id = self.engine.finishedNoteID ?? self.returnsTo, !self.engine.isRecordingNote,
              !self.showsRecording, !self.recordingIsUp, self.sheet == nil, !self.sheetIsUp else { return }
        self.engine.finishedNoteID = nil
        self.returnsTo = nil
        guard self.notes.note(id: id) != nil else { return }
        if !self.visibleNotes.contains(where: { $0.id == id }) {
            self.selectedTag = nil
            if self.isSearching { self.endSearch() }
        }
        self.sheet = .preview(id)
    }

    private func sheetDismissed() {
        self.sheetIsUp = false
        if let note = self.deletingFromPreview {
            self.deletingFromPreview = nil
            self.delete(note)
        }
        if self.engine.isRecordingNote {
            self.showRecording()
        } else {
            self.openFinishedNote()
        }
    }

    private func recordingDismissed() {
        self.recordingIsUp = false
        if self.engine.isRecordingNote {
            self.showRecording()
        } else {
            self.openFinishedNote()
        }
    }
}

/// What the notes screen shows in a sheet, one at a time.
private enum HomeSheet: Identifiable, Hashable {
    case settings
    case preview(UUID)

    var id: Self { self }
}

/// A round glass button in the title row.
private struct HeaderButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: self.action) {
            Image(systemName: self.systemImage)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(self.title)
    }
}

/// Takes the title's place while you search, with the keyboard up.
private struct SearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search notes and tags", text: self.$text)
                .focused(self.focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !self.text.isEmpty {
                Button {
                    self.text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .glassEffect(.regular.interactive(), in: .capsule)
        .onAppear {
            self.focused.wrappedValue = true
        }
    }
}

private struct NoteDay: Identifiable {
    let day: Date
    var notes: [Note]

    var id: Date { self.day }
}

/// "Today", "Yesterday" or the date, above that day's group of notes. A row rather than a section header, so it
/// scrolls away with its notes instead of sticking to the top.
private struct DayHeader: View {
    let day: Date

    var body: some View {
        Text(Self.title(for: self.day))
            .font(.title3.bold())
            .accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets(top: 18, leading: 10, bottom: 8, trailing: 10))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    static func title(for day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return String(localized: "Today") }
        if calendar.isDateInYesterday(day) { return String(localized: "Yesterday") }
        if calendar.isDate(day, equalTo: .now, toGranularity: .year) {
            return day.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        }
        return day.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

/// A note in its day's group: the first sentence, what follows, and its tags. Its time and length are in the preview.
private struct NoteRow: View {
    let note: Note
    let showsDivider: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    /// The accent is too light for small text on a light background, so light mode darkens it, as `TagChip` does.
    private var tagColor: Color {
        self.colorScheme == .dark ? Brand.accent : Brand.accent.mix(with: .black, by: 0.35)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(self.note.title)
                .font(.headline)
                .lineLimit(1)
            if !self.note.preview.isEmpty {
                Text(self.note.preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !self.note.tags.isEmpty {
                Text(self.note.tags.map { "#" + $0 }.joined(separator: "  "))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(self.tagColor)
                    .lineLimit(1)
                    .padding(.top, 2)
                    .accessibilityLabel("Tags: \(self.note.tags.joined(separator: ", "))")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .foregroundStyle(Color.primary)
        // The line between two notes of a group, from the text's edge to the group's.
        .overlay(alignment: .bottom) {
            if self.showsDivider {
                Rectangle()
                    .fill(Color(.separator))
                    .frame(height: 1 / self.displayScale)
                    .padding(.leading, 18)
            }
        }
        .contentShape(.rect)
    }
}

/// A row's piece of its group, lit up while you press it, as in Settings.
private struct GroupRowButtonStyle: ButtonStyle {
    let shape: UnevenRoundedRectangle

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? Color(.systemGray4) : Color(.secondarySystemGroupedBackground),
                in: self.shape
            )
    }
}

private enum GroupShape {
    static let cornerRadius: CGFloat = 24

    /// The first row of a group has its top corners rounded, the last its bottom ones; one alone has all four.
    static func row(isFirst: Bool, isLast: Bool) -> UnevenRoundedRectangle {
        let top = isFirst ? self.cornerRadius : 0
        let bottom = isLast ? self.cornerRadius : 0
        return UnevenRoundedRectangle(
            topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom,
            topTrailingRadius: top, style: .continuous
        )
    }
}

private extension View {
    /// A row of a group: 20 points from the screen's edges, like the title, the chips and the microphone, touching
    /// the rows above and below it.
    func groupRow() -> some View {
        self
            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

/// "Note deleted" with Undo, for a few seconds after a delete.
private struct UndoToast: View {
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            // At the largest text sizes the shorter one fits beside Undo and the microphone.
            ViewThatFits(in: .horizontal) {
                Text("Note deleted")
                Text("Deleted")
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            Button(action: self.undo) {
                Text("Undo")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .tint(Brand.accent)
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .frame(minHeight: 48)
        .glassEffect(.regular, in: .capsule)
    }
}

/// "Something went wrong" with the engine's problem. Only one screen can show it at a time: the notes screen, or the
/// sheet on top of it.
private struct ProblemAlert: ViewModifier {
    let isActive: Bool
    @Environment(DictationEngine.self) private var engine

    func body(content: Content) -> some View {
        content.alert(
            "Something went wrong",
            isPresented: Binding(
                get: { self.isActive && self.engine.problem != nil },
                set: { if !$0 { self.engine.problem = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(self.engine.problem ?? "")
        }
    }
}

/// The microphone: one tap starts a new note, with a tap you feel.
/// Starts recording the moment your finger touches it, not when you lift it.
struct RecordButton: View {
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @GestureState private var isTouching = false
    @State private var taps = 0

    var body: some View {
        // VoiceOver and keyboards press the button itself; a finger starts it from the touch below.
        Button(action: self.start) {
            // The glass adds about 7 points on each side, so the button is about 64 points across.
            Image(systemName: "mic.fill")
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 50, height: 50)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.circle)
        .tint(Brand.accent)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0).updating(self.$isTouching) { _, isTouching, _ in
                isTouching = true
            }
        )
        .onChange(of: self.isTouching) { _, isTouching in
            if isTouching { self.start() }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: self.taps)
        .accessibilityLabel("Record a note")
    }

    /// Once per recording: the button is disabled while one runs, so lifting the finger does not start it again.
    private func start() {
        guard self.isEnabled else { return }
        self.taps += 1
        self.action()
    }
}

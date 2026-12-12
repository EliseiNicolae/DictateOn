import SwiftUI

/// Live text while a note records.
struct RecordingView: View {
    @Environment(DictationEngine.self) private var engine

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if self.engine.liveText.isEmpty {
                            WaitingForWords()
                        } else {
                            Text(self.engine.liveText)
                                .font(.title3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .contentTransition(.opacity)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(20)
                }
                .onChange(of: self.engine.liveText) {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            // A bar rather than an inset: the words fade under the tags as they scroll, so the tags stay readable.
            .safeAreaBar(edge: .bottom) {
                VStack(spacing: 14) {
                    RecordingTags()
                    RecordingControls(
                        isFinishing: self.engine.phase == .finishing,
                        stop: self.engine.stop
                    )
                    .padding(.horizontal, 20)
                }
                .padding(.bottom, 8)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Discard", role: .destructive) {
                        self.engine.cancel()
                    }
                    .disabled(self.engine.phase != .listening)
                }
                ToolbarItem(placement: .principal) {
                    ElapsedTime(since: self.engine.startedAt)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }
}

private struct WaitingForWords: View {
    @Environment(DictationEngine.self) private var engine

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch self.engine.model.state {
            case .loading:
                Label("Getting the voice model ready", systemImage: "hourglass")
                    .font(.headline)
                Text("Keep talking: everything you say is recorded and written down as soon as the model is ready.")
                    .foregroundStyle(.secondary)
                ProgressView()
            case let .failed(message):
                Label("The voice model did not load", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text(message).foregroundStyle(.secondary)
            default:
                Text("Listening…")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The note's tags while it records: the ones it has, the ones heard so far, and your other tags to tap on.
private struct RecordingTags: View {
    @Environment(DictationEngine.self) private var engine
    @Environment(NoteStore.self) private var notes
    /// The note being recorded, kept while the screen closes after Stop.
    @State private var noteID: UUID?
    /// The note's tags and your most used ones, picked when the recording starts so the chips stay in place as you
    /// tap them.
    @State private var choices: [String] = []
    @State private var taps = 0

    var body: some View {
        let noteTags = self.noteID.flatMap(self.notes.note(id:))?.tags ?? []
        let heard = TagParser.extract(from: self.engine.liveText, knownTags: self.notes.allTags).tags
        let shown = Self.unique(noteTags + heard).filter { !self.choices.contains($0) } + self.choices
        VStack(alignment: .leading, spacing: 10) {
            if noteTags.isEmpty, heard.isEmpty {
                Text("Say “hashtag” and a name, like “hashtag groceries”, to tag this note.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 20)
            }
            if !shown.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(shown, id: \.self) { tag in
                            let isOnNote = noteTags.contains(tag)
                            let isHeard = heard.contains(tag)
                            TagChip(
                                tag,
                                isSelected: isOnNote || isHeard,
                                action: self.action(for: tag, isOnNote: isOnNote, isHeard: isHeard)
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .scrollIndicators(.hidden)
                // Bigger chips: you may be tapping them while you walk.
                .controlSize(.large)
                .sensoryFeedback(.selection, trigger: self.taps)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy(duration: 0.25), value: shown)
        .onChange(of: self.engine.recordingNoteID, initial: true) { _, id in
            guard let id, id != self.noteID else { return }
            self.noteID = id
            let noteTags = self.notes.note(id: id)?.tags ?? []
            self.choices = noteTags + Array(self.notes.allTags.filter { !noteTags.contains($0) }.prefix(8))
        }
    }

    /// Tapping adds the tag to the note or takes it off. A tag heard in the recording is added when you stop, so it
    /// has nothing to do.
    private func action(for tag: String, isOnNote: Bool, isHeard: Bool) -> (() -> Void)? {
        guard let id = self.noteID, isOnNote || !isHeard else { return nil }
        return {
            self.taps += 1
            if isOnNote {
                self.notes.removeTag(tag, from: id)
            } else {
                self.notes.addTag(tag, to: id)
            }
        }
    }

    private static func unique(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.filter { seen.insert($0).inserted }
    }
}

private struct RecordingControls: View {
    let isFinishing: Bool
    let stop: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 16) {
            HStack(spacing: 16) {
                LevelMeter()
                    .frame(maxWidth: .infinity)
                    .frame(height: 64)
                    .padding(.horizontal, 20)
                    .glassEffect(.regular, in: .capsule)
                Button(action: self.stop) {
                    Group {
                        if self.isFinishing {
                            ProgressView()
                        } else {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 24, weight: .semibold))
                        }
                    }
                    // The size of the notes screen's microphone, so Stop is where you just tapped.
                    .frame(width: 50, height: 50)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .tint(Brand.stop)
                .disabled(self.isFinishing)
                .accessibilityLabel("Stop recording")
            }
        }
    }
}

/// Bars that follow the microphone's loudness.
struct LevelMeter: View {
    @Environment(DictationEngine.self) private var engine
    var barCount = 24

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let level = min(1, CGFloat(self.engine.currentLevel) * 9)
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<self.barCount, id: \.self) { index in
                    let wave = (sin(time * 7 + Double(index) * 0.7) + 1) / 2
                    Capsule()
                        .fill(Brand.accent.gradient)
                        .frame(width: 4, height: max(4, 44 * level * (0.35 + 0.65 * wave)))
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.easeOut(duration: 0.08), value: level)
        }
        .accessibilityHidden(true)
    }
}

private struct ElapsedTime: View {
    let since: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, context.date.timeIntervalSince(self.since ?? context.date))
            HStack(spacing: 6) {
                Circle().fill(Brand.stop).frame(width: 8, height: 8)
                Text(Duration.seconds(seconds), format: .time(pattern: .minuteSecond))
                    .monospacedDigit()
                    .font(.headline)
            }
        }
    }
}

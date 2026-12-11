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
            .safeAreaInset(edge: .bottom) {
                RecordingControls(
                    isFinishing: self.engine.phase == .finishing,
                    stop: self.engine.stop
                )
                .padding(.horizontal, 20)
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
            case let .loading(fraction):
                Label("Getting the voice model ready", systemImage: "hourglass")
                    .font(.headline)
                Text("Keep talking: everything you say is recorded and written down as soon as the model is ready.")
                    .foregroundStyle(.secondary)
                ProgressView(value: fraction)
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
                    .frame(width: 64, height: 64)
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

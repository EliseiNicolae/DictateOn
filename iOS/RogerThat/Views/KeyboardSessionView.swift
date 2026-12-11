import SwiftUI

/// Shown when the keyboard opened the app to listen. You go back to the app you were typing in and keep talking;
/// the keyboard there shows the live text and types it when you stop.
struct KeyboardSessionView: View {
    @Environment(DictationEngine.self) private var engine

    var body: some View {
        VStack(spacing: 28) {
            Spacer(minLength: 24)
            self.content
                .frame(maxWidth: .infinity)
            Spacer(minLength: 24)
            self.actions
        }
        .padding(24)
        .background {
            LinearGradient(colors: [Brand.accent.opacity(0.22), .clear], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private var content: some View {
        if self.engine.isServingKeyboard, self.engine.phase == .listening {
            VStack(spacing: 20) {
                LevelMeter(barCount: 16)
                    .frame(width: 180, height: 64)
                    .padding(.horizontal, 16)
                    .glassEffect(.regular, in: .capsule)
                Text("Listening")
                    .font(.largeTitle.bold())
                Text(self.engine.liveText.isEmpty ? "Start talking…" : self.engine.liveText)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(self.engine.liveText.isEmpty ? .secondary : .primary)
                    .lineLimit(5)
                BackHint()
            }
        } else if self.engine.phase == .finishing {
            VStack(spacing: 16) {
                ProgressView().controlSize(.large)
                Text("Writing it down…").font(.title2.bold())
            }
        } else if let text = self.engine.lastKeyboardText {
            VStack(spacing: 16) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.green)
                Text("Roger that").font(.largeTitle.bold())
                if !text.isEmpty {
                    Text(text)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .lineLimit(6)
                        .padding(16)
                        .glassEffect(.regular, in: .rect(cornerRadius: 20))
                }
                Text("Go back to your app: the keyboard types it where your cursor was.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        } else if let problem = self.engine.problem {
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.orange)
                Text(problem)
                    .multilineTextAlignment(.center)
            }
        } else {
            ProgressView()
        }
    }

    @ViewBuilder
    private var actions: some View {
        if self.engine.isServingKeyboard, self.engine.phase == .listening {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Button("Cancel") { self.engine.cancel() }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                    Button {
                        self.engine.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .tint(Brand.stop)
                }
            }
        } else if self.engine.phase == .idle {
            Button("Close") {
                self.engine.problem = nil
                self.engine.showsKeyboardSession = false
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
    }
}

private struct BackHint: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.title2)
                .foregroundStyle(Brand.accent)
            Text("Go back to your app and keep talking: tap **◀** in the top-left corner, or swipe right along the bottom edge. Tap stop on the keyboard when you're done.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}

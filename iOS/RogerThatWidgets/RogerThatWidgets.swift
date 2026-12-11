import AppIntents
import SwiftUI
import WidgetKit

@main
struct RogerThatWidgets: WidgetBundle {
    var body: some Widget {
        RecordNoteWidget()
        RecordNoteControl()
    }
}

// MARK: - Lock Screen and Control Center button

/// A button for the Lock Screen's bottom corners (in place of the flashlight or camera) and Control Center: one tap
/// opens Roger That recording. iOS asks for Face ID first when the iPhone is locked.
struct RecordNoteControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.fluidminimal.rogerthat.record") {
            ControlWidgetButton(action: StartNoteIntent()) {
                Label("New Note", systemImage: "mic.fill")
            }
        }
        .displayName("Record a Note")
        .description("Opens Roger That and starts recording.")
    }
}

// MARK: - Home Screen and Lock Screen widget

struct RecordNoteWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RecordNote", provider: Provider()) { _ in
            RecordNoteView()
        }
        .configurationDisplayName("Record a Note")
        .description("Start a voice note with one tap.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }

    /// Nothing changes over time: one entry, never refreshed.
    struct Provider: TimelineProvider {
        func placeholder(in context: Context) -> Entry { Entry(date: .now) }
        func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry(date: .now)) }
        func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
            completion(Timeline(entries: [Entry(date: .now)], policy: .never))
        }
    }

    struct Entry: TimelineEntry {
        let date: Date
    }
}

private struct RecordNoteView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        Group {
            switch self.family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "mic.fill")
                        .font(.system(size: 24, weight: .semibold))
                }
                .accessibilityLabel("Record a note")
            case .accessoryRectangular:
                HStack(spacing: 10) {
                    ZStack {
                        AccessoryWidgetBackground().clipShape(.circle)
                        Image(systemName: "mic.fill").font(.system(size: 18, weight: .semibold))
                    }
                    .frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Roger That").font(.headline).widgetAccentable()
                        Text("New note").font(.subheadline)
                    }
                    Spacer(minLength: 0)
                }
            case .accessoryInline:
                Label("New note", systemImage: "mic.fill")
            default:
                self.homeScreen
            }
        }
        .widgetURL(KeyboardLink.recordURL)
        .containerBackground(for: .widget) {
            if self.family == .systemSmall {
                LinearGradient(
                    colors: [Brand.accent, Color(red: 0.93, green: 0.30, blue: 0.10)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
    }

    private var homeScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Circle()
                    .fill(self.renderingMode == .fullColor ? Color.white : Color.white.opacity(0.25))
                Image(systemName: "mic.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(self.renderingMode == .fullColor ? Brand.accent : Color.white)
            }
            .frame(width: 64, height: 64)
            .widgetAccentable()
            Spacer(minLength: 0)
            Text("New note")
                .font(.system(.title3, weight: .bold))
                .foregroundStyle(.white)
            Text("Roger That")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

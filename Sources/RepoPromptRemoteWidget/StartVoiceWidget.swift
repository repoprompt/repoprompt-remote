import ActivityKit
import SwiftUI
import WidgetKit

@main
struct WorkspaceVoiceWidgets: WidgetBundle {
    var body: some Widget {
        StartVoiceWidget()
        WorkspaceVoiceLiveActivity()
    }
}

private struct StartVoiceWidget: Widget {
    var body: some WidgetConfiguration {
        if #available(iOS 26.0, *) {
            return launcher.disfavoredLocations([.carPlay], for: [.systemSmall])
        }
        return launcher
    }

    private var launcher: some WidgetConfiguration {
        StaticConfiguration(kind: "RepoPromptRemote.StartVoice", provider: StartVoiceTimelineProvider()) { _ in
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(VoiceWidgetStyle.orange)
                    .frame(width: 36, height: 36)
                    .background(VoiceWidgetStyle.orange.opacity(0.17), in: Circle())
                    .widgetAccentable()
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                Text("Start Voice")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Selected workspace")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.72))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityElement(children: .combine)
            .widgetURL(WorkspaceVoiceLaunchLink.url)
            .containerBackground(VoiceWidgetStyle.background, for: .widget)
        }
        .configurationDisplayName("Start Voice")
        .description("Talk to any chat in your selected RepoPrompt workspace.")
        .supportedFamilies([.systemSmall])
    }
}

private struct StartVoiceEntry: TimelineEntry {
    let date: Date
}

private struct StartVoiceTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> StartVoiceEntry { .init(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (StartVoiceEntry) -> Void) {
        completion(.init(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StartVoiceEntry>) -> Void) {
        completion(Timeline(entries: [.init(date: .now)], policy: .never))
    }
}

private enum VoiceWidgetStyle {
    static let orange = Color(red: 0.91, green: 0.38, blue: 0.13)
    static let background = Color(red: 0.12, green: 0.12, blue: 0.11)
}

private struct WorkspaceVoiceLiveActivity: Widget {
    var body: some WidgetConfiguration {
        if #available(iOS 18.0, *) {
            return statusActivity.supplementalActivityFamilies([.small])
        }
        return statusActivity
    }

    private var statusActivity: some WidgetConfiguration {
        ActivityConfiguration(for: WorkspaceVoiceActivityAttributes.self) { context in
            statusRow(context.state.status.displayed(isStale: context.isStale))
                .padding()
        } dynamicIsland: { context in
            let status = context.state.status.displayed(isStale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.center) { statusRow(status) }
            } compactLeading: {
                voiceGlyph
            } compactTrailing: {
                Image(systemName: status.symbol)
                    .accessibilityLabel(Text(status.label))
            } minimal: {
                Image(systemName: status.symbol)
                    .accessibilityLabel(Text(status.label))
            }
        }
    }

    private func statusRow(_ status: WorkspaceVoiceGlanceStatus) -> some View {
        HStack(spacing: 8) {
            voiceGlyph
            VStack(alignment: .leading, spacing: 2) {
                Text("Workspace Voice").font(.headline)
                Text(status.label).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .accessibilityElement(children: .combine)
    }

    private var voiceGlyph: some View {
        Image(systemName: "waveform")
            .foregroundStyle(VoiceWidgetStyle.orange)
            .accessibilityHidden(true)
    }
}

private extension WorkspaceVoiceGlanceStatus {
    var label: LocalizedStringKey {
        switch self {
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .muted: "Standby · Microphone off"
        case .reconnecting: "Reconnecting"
        case .unavailable: "Status unavailable"
        }
    }

    var symbol: String {
        switch self {
        case .connecting, .reconnecting: "arrow.clockwise"
        case .connected: "waveform"
        case .muted: "mic.slash"
        case .unavailable: "exclamationmark.circle"
        }
    }
}

import SwiftUI

struct RemoteSessionStatusPlate: View {
    @Environment(\.colorScheme) private var colorScheme

    let row: RemoteSessionNavigationRow

    private var color: Color {
        switch row.status {
        case .opening, .working: return .remoteWarmOrange
        case .waiting: return .remoteSuccess
        case .blocked: return .remoteWarning
        case .completed: return .remoteSuccess
        case .failed: return .remoteFailure
        case .unreadNarrative: return .remoteWarmOrange
        case .idle, .cancelled: return .secondary
        }
    }

    private var hasUnseenHalo: Bool {
        switch row.status {
        case let .waiting(unseen), let .blocked(unseen), let .completed(unseen), let .failed(unseen):
            return unseen
        case .unreadNarrative:
            return true
        default:
            return false
        }
    }

    private var unseenFillOpacity: Double {
        colorScheme == .dark ? 0.24 : 0.28
    }

    private var unseenBorderOpacity: Double {
        colorScheme == .dark ? 0.50 : 0.65
    }

    private var showsCollapsedSubtreeActivityDot: Bool {
        row.isCollapsed
            && !hasUnseenHalo
            && !row.status.isRunning
            && (row.unseenDescendantCount > 0 || row.activeDescendantCount > 0)
    }

    var body: some View {
        statusGlyph
            .frame(width: 22, height: 22)
            .background(hasUnseenHalo ? color.opacity(unseenFillOpacity) : .clear, in: Circle())
            .overlay {
                if hasUnseenHalo {
                    Circle()
                        .strokeBorder(color.opacity(unseenBorderOpacity), lineWidth: 1)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showsCollapsedSubtreeActivityDot {
                    Circle()
                        .fill(Color.remoteWarmOrange)
                        .frame(width: 6, height: 6)
                        .offset(x: 1, y: -1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if row.status == .opening || row.status == .working {
            ProgressView().controlSize(.mini).tint(color)
        } else {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
        }
    }

    private var symbol: String {
        switch row.status {
        case .opening, .working: "arrow.clockwise"
        case .waiting: "hand.raised.fill"
        case .blocked: "exclamationmark"
        case .completed: "checkmark"
        case .failed: "xmark"
        case .cancelled: "minus"
        case .unreadNarrative: "circle.fill"
        case .idle: row.depth == 0 ? "bubble.left" : "arrow.turn.down.right"
        }
    }

    private var accessibilityLabel: String {
        let identity = row.depth == 0 ? "Root chat" : "Child chat, level \(row.depth)"
        let state: String
        switch row.status {
        case .idle: state = "idle"
        case .opening: state = "opening"
        case .working: state = "working"
        case .waiting: state = "waiting for your input"
        case .blocked: state = "blocked"
        case .completed: state = "completed"
        case .failed: state = "failed"
        case .cancelled: state = "cancelled"
        case .unreadNarrative: state = "new activity"
        }
        var parts = [identity, state]
        if row.unseenDescendantCount > 0 {
            parts.append("\(row.unseenDescendantCount) child \(row.unseenDescendantCount == 1 ? "chat needs" : "chats need") attention")
        } else if row.activeDescendantCount > 0 {
            parts.append("\(row.activeDescendantCount) active child \(row.activeDescendantCount == 1 ? "chat" : "chats")")
        }
        return parts.joined(separator: ", ")
    }
}

import RepoPromptRemoteProtocol
import SwiftUI

enum RemoteConnectionStatusStyle {
    static func color(
        connectionState: RemoteAppModel.ConnectionState,
        isRecovering: Bool
    ) -> Color {
        if connectionState == .connected { return .remoteSuccess }
        return isRecovering ? .remoteWarning : .remoteFailure
    }
}

/// Navigation bar title with the connection state as a status line beneath it.
struct RemoteNavigationStatusHeader: View {
    let title: String
    let status: String
    let color: Color

    var body: some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(status)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(status)
    }
}

struct RemoteWorkspaceButton: View {
    let workspace: RemoteWorkspaceSummary?
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: workspace?.isOpen == true ? "folder.fill" : "folder")
                    .foregroundStyle(Color.remoteWarmOrange)
                    .frame(width: 18)
                Text(workspace?.name ?? "Choose a project")
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityHint("Shows available projects")
    }
}

struct RemoteConnectionDetailsView: View {
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @Environment(RemotePairingCoordinator.self) private var pairingCoordinator
    @Environment(\.dismiss) private var dismiss

    let onReconnect: () -> Void

    private var statusColor: Color {
        RemoteConnectionStatusStyle.color(
            connectionState: connectionSupervisor.connectionState,
            isRecovering: connectionSupervisor.isRecovering
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(sessionStore.snapshot?.desktop.displayName ?? "Paired Mac")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 8)
                        Text(pairingCoordinator.pairingProgress ?? connectionSupervisor.connectionStatusLabel)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)

                    if let lastSyncAt = sessionStore.lastSyncAt {
                        LabeledContent("Last sync") {
                            Text(lastSyncAt, format: .dateTime.month().day().hour().minute())
                        }
                    }

                    if connectionSupervisor.connectionState != .connected {
                        if let issue = connectionSupervisor.connectionIssue {
                            Text(issue)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !connectionSupervisor.isRecovering {
                            Button("Reconnect", action: onReconnect)
                                .buttonStyle(.borderedProminent)
                                .frame(minHeight: 44)
                        }
                    }
                }
                .font(.footnote)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(idealWidth: 320, idealHeight: 240)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

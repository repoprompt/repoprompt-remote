import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteChatDetailsView: View {
    private struct LineageTarget {
        let title: String
        let workspaceID: String
        let workspaceName: String?
    }

    @Environment(RemoteSessionStore.self) private var sessionStore
    @EnvironmentObject private var model: RemoteAppModel
    @Environment(\.dismiss) private var dismiss

    let session: SessionRow
    let isInlineInspector: Bool
    let onSelectSession: (UUID, String?) -> Void

    private var workflow: RemoteWorkflowDescriptor? {
        if let workflowID = session.workflowID,
           let descriptor = sessionStore.workflowCatalog.first(where: { $0.id == workflowID })
        {
            return descriptor
        }
        if let name = session.workflow {
            return sessionStore.workflowCatalog.first(where: { $0.displayName == name })
        }
        return nil
    }

    private var agentName: String? {
        guard let agent = session.agent else { return nil }
        return sessionStore.agentCatalog.first(where: { $0.id == agent })?.displayName ?? agent
    }

    var body: some View {
        if isInlineInspector {
            detailsList
        } else {
            NavigationStack {
                detailsList
                    .navigationTitle("Chat details")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                        }
                    }
            }
        }
    }

    private var detailsList: some View {
        RemoteCompactList {
            RemoteConnectionSection(onReconnect: model.retryConnection)

            Section("Run") {
                HStack(spacing: 6) {
                    RemoteRunStateBadge(state: session.runState)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.status).font(.footnote.weight(.semibold))
                    }
                }
                if let activity = session.latestMeaningfulActivity {
                    LabeledContent("Activity", value: activity)
                }
                if let started = session.runStartedAt {
                    LabeledContent("Started") {
                        Text(started, format: .dateTime.month().day().hour().minute())
                    }
                }
            }

            if workflow != nil || session.workflow != nil {
                Section("Workflow") {
                    if let workflow {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(workflow.displayName)
                                if let description = workflow.descriptionText {
                                    Text(description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: workflow.iconName ?? "sparkles")
                                .foregroundStyle(Color(remoteHex: workflow.accentColorHex) ?? .remoteWarmOrange)
                        }
                    } else if let legacyName = session.workflow {
                        LabeledContent("Workflow", value: legacyName)
                    }
                }
            }

            Section("Agent") {
                optionalContent("Agent", agentName)
                optionalContent("Model", session.model)
                optionalContent("Reasoning", session.reasoningEffort)
            }

            if session.worktreeSummary != nil || session.mergeAttention != nil {
                Section("Workspace state") {
                    optionalLabel("Worktree", session.worktreeSummary, icon: "arrow.triangle.branch")
                    optionalLabel("Merge", session.mergeAttention, icon: "arrow.triangle.merge")
                }
            }

            if let failure = session.failureSummary {
                Section("Failure") {
                    Label(failure, systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(Color.remoteFailure)
                }
            }

            if session.parentSessionID != nil || !session.childSessionIDs.isEmpty {
                Section("Lineage") {
                    if let parentID = session.parentSessionID {
                        lineageButton(id: parentID, relationship: "Parent", icon: "arrow.turn.up.left")
                    }
                    ForEach(session.childSessionIDs, id: \.self) { childID in
                        lineageButton(id: childID, relationship: "Child agent", icon: "arrow.turn.down.right")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func optionalContent(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty { LabeledContent(label, value: value) }
    }

    @ViewBuilder
    private func optionalLabel(_ label: String, _ value: String?, icon: String) -> some View {
        if let value, !value.isEmpty {
            Label {
                LabeledContent(label, value: value)
            } icon: {
                Image(systemName: icon)
            }
        }
    }

    private func lineageTarget(for id: UUID) -> LineageTarget? {
        if let live = sessionStore.session(id: id) {
            return LineageTarget(
                title: live.title,
                workspaceID: live.workspaceID,
                workspaceName: crossWorkspaceName(for: live.workspaceID)
            )
        }
        if let chat = sessionStore.chatList(for: session.workspaceID).first(where: { $0.id == id }) {
            return LineageTarget(
                title: chat.title,
                workspaceID: chat.workspaceID,
                workspaceName: nil
            )
        }
        for (workspaceID, history) in sessionStore.workspaceHistory {
            if let entry = history.entries.first(where: { $0.id == id }) {
                return LineageTarget(
                    title: entry.sessionName,
                    workspaceID: workspaceID,
                    workspaceName: crossWorkspaceName(for: workspaceID)
                )
            }
        }
        if let provisional = sessionStore.provisionalSessionRoutes[id] {
            return LineageTarget(
                title: provisional.title,
                workspaceID: provisional.workspaceID,
                workspaceName: crossWorkspaceName(for: provisional.workspaceID)
            )
        }
        return nil
    }

    private func crossWorkspaceName(for workspaceID: String) -> String? {
        guard workspaceID != session.workspaceID else { return nil }
        return sessionStore.workspaces.first(where: { $0.workspaceID == workspaceID })?.name
    }

    private func lineageButton(id: UUID, relationship: String, icon: String) -> some View {
        let target = lineageTarget(for: id)
        return Button {
            if !isInlineInspector { dismiss() }
            onSelectSession(id, target?.workspaceID)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(target?.title ?? relationship)
                        .lineLimit(2)
                    if let workspaceName = target?.workspaceName {
                        Text(workspaceName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: icon)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .disabled(target == nil)
    }
}

/// The paired Mac and its connection state, shown at the top of the details sheet.
struct RemoteConnectionSection: View {
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @Environment(RemotePairingCoordinator.self) private var pairingCoordinator

    let onReconnect: () -> Void

    private var color: Color {
        RemoteConnectionStatusStyle.color(
            connectionState: connectionSupervisor.connectionState,
            isRecovering: connectionSupervisor.isRecovering
        )
    }

    var body: some View {
        Section("Mac") {
            HStack(spacing: 6) {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(sessionStore.snapshot?.desktop.displayName ?? "Paired Mac")
                Spacer(minLength: 12)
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
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !connectionSupervisor.isRecovering {
                    Button("Reconnect", action: onReconnect)
                        .frame(minHeight: 44)
                }
            }
        }
    }
}

struct RemoteRunStateBadge: View {
    let state: RemoteRunState

    var body: some View {
        Group {
            switch state {
            case .opening, .working:
                ProgressView().controlSize(.small).tint(Color.remoteWarmOrange)
            case .waitingForInput:
                Image(systemName: "hand.raised.circle.fill").foregroundStyle(Color.remoteSuccess)
            case .blocked:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.remoteWarning)
            case .completed:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.remoteSuccess)
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.remoteFailure)
            case .cancelled:
                Image(systemName: "xmark.circle").foregroundStyle(.secondary)
            case .idle:
                Image(systemName: "circle").foregroundStyle(.secondary)
            }
        }
        .frame(width: 18, height: 18)
    }
}

import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteChatSidebar<ProjectButton: View>: View {
    let workspace: RemoteWorkspaceSummary?
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let hasMore: Bool
    let isConnected: Bool
    let rows: [RemoteSessionNavigationRow]
    let selection: UUID?
    var registerSearchShortcut = true
    let onSelect: (RemoteChatListItem) -> Void
    let onNewSession: (() -> Void)?
    let onResumeDraft: (() -> Void)?
    let onRetryHistory: () -> Void
    let onLoadMore: () -> Void
    let onConnectionDetails: () -> Void
    let onSettings: () -> Void
    @ViewBuilder let projectButton: () -> ProjectButton

    @State private var search = ""
    @FocusState private var searchPresented: Bool

    private func endSearch() {
        searchPresented = false
        search = ""
    }

    private func select(_ item: RemoteChatListItem) {
        endSearch()
        onSelect(item)
    }

    // Filtering and collapsing a column can clear List's selection. Only a
    // positive selection should change the conversation in the detail column.
    private var selectedRow: Binding<UUID?> {
        Binding(get: { selection }, set: { id in
            if let item = rows.first(where: { $0.id == id })?.item {
                select(item)
            }
        })
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? rows : rows.filter { $0.matches(query) }
        let filtering = searchPresented || !query.isEmpty
        ScrollViewReader { proxy in
            List(selection: selectedRow) {
                Group {
                    if !filtering {
                        projectButton()
                        if let workspace, let onResumeDraft {
                            RemoteNewChatDraftButton(workspaceID: workspace.workspaceID, action: onResumeDraft)
                        }
                    }
                    ForEach(matches) { row in
                        RemoteSessionRowContent(
                            row: row,
                            isSelected: selection == row.id,
                            showsSelectionBackground: false
                        )
                        .tag(row.id)
                    }
                    if matches.isEmpty, !query.isEmpty {
                        Text("No matching chats")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if query.isEmpty || hasMore || historyPhase == .loading || historyPhase == .failed {
                        RemoteHistoryFooter(
                            phase: historyPhase,
                            hasWorkspace: workspace != nil,
                            isEmpty: rows.isEmpty,
                            isConnected: isConnected,
                            hasMore: hasMore,
                            onRetry: onRetryHistory,
                            onLoadMore: onLoadMore
                        )
                    }
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                .listRowSeparator(.hidden)
            }
            .id(workspace?.workspaceID)
            .listStyle(.plain)
            .remoteCompactList()
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .top, spacing: 0) {
                RemoteSearchField(
                    title: "Search chats",
                    text: $search,
                    focus: $searchPresented,
                    singleMatch: !query.isEmpty && matches.count == 1,
                    registerKeyboardShortcut: registerSearchShortcut
                ) {
                    searchPresented = false
                    if !query.isEmpty, matches.count == 1, let match = matches.first {
                        select(match.item)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.background)
            }
            .onChange(of: workspace?.workspaceID) { _, _ in endSearch() }
            .onChange(of: selection, initial: true) { _, id in
                guard let id else { return }
                if !matches.contains(where: { $0.id == id }) { endSearch() }
                proxy.scrollTo(id)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !filtering {
                RemoteNavigationFooter(
                    onConnectionDetails: onConnectionDetails,
                    onSettings: onSettings
                )
                .padding(.leading, 12)
                .background(.background)
            }
        }
        .navigationTitle("Workspace")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let onNewSession {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onNewSession) {
                        Label("New session", systemImage: "square.and.pencil")
                    }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(workspace == nil)
                }
            }
        }
    }
}

/// Shared row presentation used by both iPad `RemoteChatSidebar` and iPhone `RemoteNavigationDrawer`
/// so search matches and saved chats display title, subtitle/preview, status plate, and draft badge consistently.
struct RemoteSessionRowContent: View {
    let row: RemoteSessionNavigationRow
    let isSelected: Bool
    let showsSelectionBackground: Bool

    var body: some View {
        HStack(spacing: 8) {
            RemoteSessionStatusPlate(row: row)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.item.title)
                    .font(.footnote.weight(isSelected ? .semibold : .medium))
                    .lineLimit(2)
                Text(row.item.detail ?? row.item.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            RemoteDraftIndicator(item: row.item)
        }
        .padding(.leading, CGFloat(min(row.depth, 5)) * 8)
        .padding(.horizontal, showsSelectionBackground ? 5 : 0)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            showsSelectionBackground && isSelected ? Color.remoteWarmOrange.opacity(0.13) : .clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(showsSelectionBackground && isSelected ? .isSelected : [])
    }
}

struct RemoteDraftIndicator: View {
    @Environment(RemoteComposerDraftStore.self) private var composerDrafts
    let item: RemoteChatListItem

    var body: some View {
        let key = RemoteDraftKey(workspaceID: item.workspaceID, sessionID: item.id)
        if let indicator = composerDrafts.indicators[key] {
            Text(indicator == .sending ? "Sending" : "Draft")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .foregroundStyle(Color.remoteWarmOrange)
                .background(.background, in: Capsule())
                .layoutPriority(1)
        }
    }
}

struct RemoteNewChatDraftButton: View {
    @Environment(RemoteComposerDraftStore.self) private var composerDrafts
    let workspaceID: String
    let action: () -> Void

    var body: some View {
        let key = RemoteDraftKey(workspaceID: workspaceID, sessionID: nil)
        if let indicator = composerDrafts.indicators[key] {
            Button(action: action) {
                Label(indicator == .sending ? "Sending…" : "Resume draft", systemImage: "square.and.pencil")
                    .font(.footnote.weight(.semibold))
                    .accessibilityLabel(indicator == .sending ? "Sending new chat" : "Resume new chat draft")
                    .multilineTextAlignment(.leading)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
    }
}

struct RemoteHistoryFooter: View {
    let phase: RemoteWorkspaceHistory.Phase?
    let hasWorkspace: Bool
    let isEmpty: Bool
    let isConnected: Bool
    let hasMore: Bool
    let onRetry: () -> Void
    let onLoadMore: () -> Void

    @ViewBuilder
    var body: some View {
        if !isConnected {
            if hasWorkspace, isEmpty || phase == .failed {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Offline — connect to load saved chats.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Reconnect", action: onRetry)
                        .font(.footnote.weight(.medium))
                        .frame(minHeight: 44, alignment: .leading)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
        } else {
            switch phase {
            case .loading?, nil:
                if hasWorkspace {
                    ProgressView(isEmpty || !hasMore ? "Loading saved chats…" : "Loading earlier chats…")
                        .controlSize(.small)
                        .padding(8)
                }
            case .failed?:
                Button(
                    hasMore && !isEmpty ? "Retry loading earlier chats" : "Retry loading saved chats",
                    action: hasMore && !isEmpty ? onLoadMore : onRetry
                )
                .font(.footnote)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .buttonStyle(.borderless)
                .padding(.horizontal, 8)
            case .limited?:
                Text("Update the Mac to see all saved chats.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
            case .loaded?:
                if isEmpty {
                    Text("No chats in this project yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(8)
                } else if hasMore {
                    Button(action: onLoadMore) {
                        Label("Load earlier chats", systemImage: "clock.arrow.circlepath")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8)
                }
            }
        }
    }
}

struct RemoteNavigationFooter: View {
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor

    let onConnectionDetails: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onConnectionDetails) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(connectionStatusColor)
                        .frame(width: 6, height: 6)
                    Text(sessionStore.snapshot?.desktop.displayName ?? "Paired Mac")
                        .font(.caption.weight(.semibold))
                    Text(connectionSupervisor.connectionStatusLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows connection details")

            Button(action: onSettings) {
                Image(systemName: "gearshape")
                    .font(.subheadline)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Settings")
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)
        }
        .font(.footnote.weight(.medium))
    }

    private var connectionStatusColor: Color {
        RemoteConnectionStatusStyle.color(
            connectionState: connectionSupervisor.connectionState,
            isRecovering: connectionSupervisor.isRecovering
        )
    }
}

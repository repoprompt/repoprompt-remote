import SwiftUI
import RepoPromptRemoteProtocol

struct RemoteChatSidebar<ProjectButton: View>: View {
    let workspace: RemoteWorkspaceSummary?
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let rows: [RemoteSessionNavigationRow]
    let selection: UUID?
    let onSelect: (RemoteChatListItem) -> Void
    let onNewSession: (() -> Void)?
    let onResumeDraft: (() -> Void)?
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
                        RemoteChatSidebarRow(row: row)
                            .tag(row.id)
                    }
                    if matches.isEmpty, !query.isEmpty {
                        Text("No matching chats").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        RemoteHistoryFooter(phase: historyPhase, hasWorkspace: workspace != nil, isEmpty: rows.isEmpty)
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
                    title: "Search chats", text: $search, focus: $searchPresented,
                    singleMatch: !query.isEmpty && matches.count == 1
                ) {
                    searchPresented = false
                    if !query.isEmpty, matches.count == 1, let match = matches.first { select(match.item) }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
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
                RemoteNavigationFooter(onSettings: onSettings)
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

private struct RemoteChatSidebarRow: View {
    let row: RemoteSessionNavigationRow

    var body: some View {
        HStack(spacing: 7) {
            RemoteSessionStatusPlate(row: row)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.item.title)
                    .font(.footnote.weight(.semibold))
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
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct RemoteDraftIndicator: View {
    @EnvironmentObject private var model: RemoteAppModel
    let item: RemoteChatListItem

    var body: some View {
        let key = RemoteDraftKey(workspaceID: item.workspaceID, sessionID: item.id)
        if let indicator = model.composerDrafts.indicators[key] {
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
    @EnvironmentObject private var model: RemoteAppModel
    let workspaceID: String
    let action: () -> Void

    var body: some View {
        let key = RemoteDraftKey(workspaceID: workspaceID, sessionID: nil)
        if let indicator = model.composerDrafts.indicators[key] {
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
    @EnvironmentObject private var model: RemoteAppModel
    let phase: RemoteWorkspaceHistory.Phase?
    let hasWorkspace: Bool
    let isEmpty: Bool

    @ViewBuilder
    var body: some View {
        switch phase {
        case .loading?, nil:
            if hasWorkspace {
                ProgressView("Loading saved chats…")
                    .controlSize(.small)
                    .padding(8)
            }
        case .failed?:
            Button("Retry loading saved chats", action: model.retryChatList)
                .font(.footnote)
                .padding(8)
        case .limited?:
            Text("Update the Mac to see all saved chats.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(8)
        default:
            if isEmpty {
                Text("No chats in this project yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
    }
}

struct RemoteWorkspaceButton: View {
    @EnvironmentObject private var model: RemoteAppModel
    let workspace: RemoteWorkspaceSummary?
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
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .font(.footnote)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.workspaces.isEmpty)
        .accessibilityHint("Shows available projects")
    }
}

struct RemoteNavigationFooter: View {
    @EnvironmentObject private var model: RemoteAppModel
    @State private var showingConnectionDetails = false
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button { showingConnectionDetails = true } label: {
                HStack(spacing: 6) {
                    Circle().fill(connectionStatusColor).frame(width: 6, height: 6)
                    Text(model.snapshot?.desktop.displayName ?? "Paired Mac")
                        .font(.caption.weight(.semibold))
                    Text(model.connectionStatusLabel)
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows connection details")
            .popover(isPresented: $showingConnectionDetails, attachmentAnchor: .rect(.bounds)) {
                RemoteConnectionDetailsView()
                    .environmentObject(model)
                    .presentationDetents([.medium, .large])
                    .presentationCompactAdaptation(.sheet)
            }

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
        if model.connectionState == .connected { return .green }
        return model.isRecovering ? .yellow : .red
    }
}

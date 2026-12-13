import SwiftUI
import RepoPromptRemoteProtocol

struct RemoteChatSidebar<ProjectButton: View>: View {
    let workspace: RemoteWorkspaceSummary?
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let rows: [RemoteSessionNavigationRow]
    let selection: UUID?
    let onSelect: (RemoteChatListItem) -> Void
    let onNewSession: (() -> Void)?
    let onSettings: () -> Void
    @ViewBuilder let projectButton: () -> ProjectButton
    @State private var search = ""

    // Filtering and collapsing a column can clear List's selection. Only a
    // positive selection should change the conversation in the detail column.
    private var selectedRow: Binding<UUID?> {
        Binding(get: { selection }, set: { id in
            if let item = rows.first(where: { $0.id == id })?.item {
                onSelect(item)
            }
        })
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = rows.filter { $0.matches(query) }
        ScrollViewReader { proxy in
            List(selection: selectedRow) {
                projectButton()
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)

                Section("Chats") {
                    ForEach(matches) { row in
                        RemoteChatSidebarRow(row: row)
                            .tag(row.id)
                    }
                    if matches.isEmpty, !query.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                    RemoteHistoryFooter(phase: historyPhase, hasWorkspace: workspace != nil, isEmpty: rows.isEmpty)
                }
            }
            .id(workspace?.workspaceID)
            .listStyle(.sidebar)
            .searchable(text: $search, placement: .sidebar, prompt: "Search chats")
            .onChange(of: workspace?.workspaceID) { _, _ in search = "" }
            .onChange(of: selection, initial: true) { _, id in
                guard let id else { return }
                if !matches.contains(where: { $0.id == id }) { search = "" }
                proxy.scrollTo(id)
            }
        }
        .safeAreaInset(edge: .bottom) {
            RemoteNavigationFooter(onSettings: onSettings)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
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
        HStack(spacing: 10) {
            RemoteSessionStatusPlate(row: row)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text(row.item.detail ?? row.item.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(min(row.depth, 5)) * 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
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
            HStack(spacing: 10) {
                WorkspaceMark(isOpen: workspace?.isOpen == true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Project").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text(workspace?.name ?? "Choose a project")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.leading)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
                Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.background.opacity(0.72), in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).stroke(.quaternary, lineWidth: 1) }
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
        VStack(alignment: .leading, spacing: 10) {
            Button { showingConnectionDetails = true } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(connectionStatusColor)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.snapshot?.desktop.displayName ?? "Paired Mac")
                            .font(.footnote.weight(.semibold))
                        Text(model.connectionStatusLabel)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(10)
                .frame(minHeight: 44)
                .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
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
                HStack(spacing: 10) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 28, height: 28)
                    Text("Settings")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)
        }
        .font(.subheadline.weight(.medium))
    }

    private var connectionStatusColor: Color {
        if model.connectionState == .connected { return .green }
        return model.isRecovering ? .yellow : .red
    }
}

private struct WorkspaceMark: View {
    let isOpen: Bool

    var body: some View {
        Image(systemName: isOpen ? "folder.fill" : "folder")
            .font(.title3.weight(.semibold))
            .foregroundStyle(Color.remoteWarmOrange)
            .frame(width: 34, height: 34)
            .background(Color.remoteWarmOrange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

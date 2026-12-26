import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteWorkspacePicker: View {
    private struct Row: Identifiable {
        let workspace: RemoteWorkspaceSummary
        let repositorySummary: String?

        var id: String { workspace.workspaceID }
        var isOpen: Bool { workspace.isOpen }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @EnvironmentObject private var model: RemoteAppModel
    @State private var searchText = ""
    @FocusState private var projectSearchFocused: Bool
    @State private var errorMessage: String?

    let selectedWorkspaceID: String?
    let onSelectWorkspace: (String) -> Void

    private var canControlChat: Bool {
        connectionSupervisor.connectionState == .connected && sessionStore.canDraftChat
    }

    var body: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = matchingRows(for: query)
        let openRows = rows.filter(\.isOpen)
        let otherRows = rows.filter { !$0.isOpen }

        NavigationStack {
            List {
                if !openRows.isEmpty {
                    Section("Open") {
                        ForEach(openRows, content: workspacePickerRow)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 10))
                    }
                }
                if !otherRows.isEmpty {
                    Section("Other Projects") {
                        ForEach(otherRows, content: workspacePickerRow)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 10))
                    }
                }
            }
            .listStyle(.plain)
            .remoteCompactList()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Projects")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: 0) {
                RemoteSearchField(
                    title: "Search projects",
                    text: $searchText,
                    focus: $projectSearchFocused,
                    registerKeyboardShortcut: true
                ) {
                    projectSearchFocused = false
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.background)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay {
                if rows.isEmpty {
                    if query.isEmpty {
                        Label("No projects", systemImage: "folder")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("No matches")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(7)
                        .background(.background)
                }
            }
        }
    }

    private func matchingRows(for query: String) -> [Row] {
        let liveWorkspaces = sessionStore.workspaces
        let nameCounts = liveWorkspaces.reduce(into: [String: Int]()) { counts, workspace in
            counts[workspace.name, default: 0] += 1
        }
        return liveWorkspaces.compactMap { workspace in
            let matchesName = query.isEmpty || workspace.name.localizedStandardContains(query)
            let matchesRepository = !matchesName && workspace.repositoryRootSummary?.localizedStandardContains(query) == true
            guard matchesName || matchesRepository else { return nil }

            let showsRepository = matchesRepository || nameCounts[workspace.name, default: 0] > 1
            let repositorySummary = showsRepository ? workspace.repositoryRootSummary.flatMap { summary in
                summary.isEmpty || summary == workspace.name ? nil : summary
            } : nil
            return Row(workspace: workspace, repositorySummary: repositorySummary)
        }
    }

    private func workspacePickerRow(_ row: Row) -> some View {
        let workspace = row.workspace
        let isSelected = workspace.workspaceID == selectedWorkspaceID
        let workspaceID = UUID(uuidString: workspace.workspaceID)
        let pending = sessionStore.pendingWorkspacePresentation.flatMap { $0.workspaceID == workspaceID ? $0 : nil }
        let status = if let pending {
            pending.isOpen ? "Opening on Mac…" : "Closing on Mac…"
        } else {
            workspace.isOpen ? "Open on Mac" : "Closed on Mac"
        }

        return HStack(spacing: 8) {
            Button {
                dismiss()
                onSelectWorkspace(workspace.workspaceID)
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(workspace.name)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                        if let repositorySummary = row.repositorySummary {
                            Text(repositorySummary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if pending != nil {
                            Text(status)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel(workspace.name)
            .accessibilityValue([row.repositorySummary, status].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if workspace.supportsPresentationControl == true, let workspaceID {
                Toggle("Open \(workspace.name) on Mac", isOn: Binding(
                    get: { pending?.isOpen ?? workspace.isOpen },
                    set: { isOpen in
                        guard isOpen != workspace.isOpen else { return }
                        errorMessage = nil
                        let request = RemoteWorkspacePresentation(workspaceID: workspaceID, isOpen: isOpen)
                        Task {
                            do {
                                try await model.setWorkspacePresentation(request)
                            } catch is CancellationError {
                            } catch {
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(.green)
                .fixedSize()
                .disabled(!canControlChat || sessionStore.pendingWorkspacePresentation != nil)
            }
        }
    }
}

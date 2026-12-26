import RepoPromptRemoteProtocol
import SwiftUI

enum RemoteWorkflowCatalogOrdering {
    static func ordered(_ workflows: [RemoteWorkflowDescriptor]) -> [RemoteWorkflowDescriptor] {
        guard workflows.contains(where: { $0.featuredRank != nil }) else {
            return workflows
        }
        return workflows.enumerated().sorted { lhs, rhs in
            switch (lhs.element.featuredRank, rhs.element.featuredRank) {
            case let (left?, right?) where left != right: return left < right
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    static func reconciledSelection(
        _ selectedWorkflowID: String?,
        in workflows: [RemoteWorkflowDescriptor]
    ) -> String? {
        guard let selectedWorkflowID else { return nil }
        return workflows.contains(where: { $0.id == selectedWorkflowID }) ? selectedWorkflowID : nil
    }
}

struct RemoteWorkflowLaunchView: View {
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @EnvironmentObject private var model: RemoteAppModel

    let workspace: RemoteWorkspaceSummary?
    @Bindable var draft: RemoteComposerDraft
    let onCancel: () -> Void

    @State private var confirmingClose = false
    @State private var showsAllWorkflows = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var liveWorkspace: RemoteWorkspaceSummary? {
        guard let workspace else { return nil }
        return sessionStore.workspaces.first(where: { $0.workspaceID == workspace.workspaceID })
    }

    private var canControlChat: Bool {
        connectionSupervisor.connectionState == .connected && sessionStore.canDraftChat
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 400 : 238), spacing: 6, alignment: .top)]
    }

    private var orderedWorkflows: [RemoteWorkflowDescriptor] {
        RemoteWorkflowCatalogOrdering.ordered(sessionStore.workflowCatalog)
    }

    private var featuredWorkflows: [RemoteWorkflowDescriptor] {
        orderedWorkflows.filter { $0.featuredRank != nil }
    }

    private var primaryWorkflows: [RemoteWorkflowDescriptor] {
        featuredWorkflows.isEmpty ? orderedWorkflows : featuredWorkflows
    }

    private var remainingWorkflows: [RemoteWorkflowDescriptor] {
        guard !featuredWorkflows.isEmpty else { return [] }
        return orderedWorkflows.filter { $0.featuredRank == nil }
    }

    var body: some View {
        Group {
            if let activeWorkspace = liveWorkspace {
                launchContent(for: activeWorkspace)
            } else {
                Color.clear
            }
        }
        .onAppear {
            if liveWorkspace == nil {
                onCancel()
            }
        }
        .onChange(of: liveWorkspace?.workspaceID) { _, workspaceID in
            if workspaceID == nil {
                onCancel()
            }
        }
    }

    private func launchContent(for activeWorkspace: RemoteWorkspaceSummary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                Label(activeWorkspace.name, systemImage: "folder")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)

                interviewOption

                if orderedWorkflows.isEmpty {
                    fallbackCard
                } else {
                    workflowCard(nil)

                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(primaryWorkflows, id: \.id) { workflow in
                            workflowCard(workflow)
                        }
                    }

                    if !remainingWorkflows.isEmpty {
                        DisclosureGroup(isExpanded: $showsAllWorkflows) {
                            LazyVGrid(columns: columns, spacing: 2) {
                                ForEach(remainingWorkflows, id: \.id) { workflow in
                                    workflowCard(workflow)
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text("All workflows")
                                .font(.footnote.weight(.semibold))
                                .frame(minHeight: 44, alignment: .leading)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 6)
            .frame(maxWidth: RemoteConversationLayout.maxWidth)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .disabled(draft.pendingSendID != nil)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RemoteChatComposer(draft: draft, runState: nil)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Cancel") {
                    if draft.hasContent || draft.isLoading {
                        confirmingClose = true
                    } else {
                        onCancel()
                    }
                }
                .disabled(draft.pendingSendID != nil)
                .keyboardShortcut(.cancelAction)
                .confirmationDialog("Keep this draft?", isPresented: $confirmingClose, titleVisibility: .visible) {
                    Button("Keep Draft", action: onCancel)
                    Button("Discard Draft", role: .destructive) {
                        draft.discard()
                        onCancel()
                    }
                    Button("Continue Editing", role: .cancel) {}
                } message: {
                    Text("Reopen New Session in this project to continue while the app is running.")
                }
            }
        }
        .onChange(of: sessionStore.workflowCatalog, initial: true) { _, catalog in
            draft.workflowID = RemoteWorkflowCatalogOrdering.reconciledSelection(draft.workflowID, in: catalog)
            if remainingWorkflows.contains(where: { $0.id == draft.workflowID }) { showsAllWorkflows = true }
        }
    }

    private var interviewOption: some View {
        Toggle("Interview first", isOn: $draft.interviewFirst)
            .font(.footnote.weight(.medium))
            .controlSize(.small)
            .tint(Color.remoteWarmOrange)
            .disabled(!canControlChat)
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .accessibilityHint("Ask clarifying questions before starting work.")
    }

    private var fallbackCard: some View {
        Label("This Mac does not offer workflows.", systemImage: "sparkles")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
    }

    private func workflowCard(_ workflow: RemoteWorkflowDescriptor?) -> some View {
        let accent = Color(remoteHex: workflow?.accentColorHex) ?? .remoteWarmOrange
        let selected = draft.workflowID == workflow?.id
        let title = workflow?.displayName ?? "No workflow"
        return Button {
            draft.workflowID = workflow?.id
        } label: {
            HStack(spacing: 7) {
                Image(systemName: workflow?.iconName ?? "sparkles")
                    .font(.footnote)
                    .foregroundStyle(accent)
                    .frame(width: 17)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.footnote.weight(.semibold))
                    if let description = workflow?.descriptionText, !description.isEmpty {
                        Text(description)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(selected || typeSize.isAccessibilitySize ? nil : 1)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(minHeight: 44)
            .background(selected ? accent.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension Color {
    init?(remoteHex value: String?) {
        guard var value else { return nil }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, let rgb = UInt64(value, radix: 16) else { return nil }
        self.init(
            .sRGB,
            red: Double((rgb >> 16) & 0xff) / 255,
            green: Double((rgb >> 8) & 0xff) / 255,
            blue: Double(rgb & 0xff) / 255,
            opacity: 1
        )
    }
}

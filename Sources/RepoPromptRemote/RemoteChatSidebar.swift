import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteChatSidebar<ProjectButton: View>: View {
    let workspace: RemoteWorkspaceSummary?
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let hasMore: Bool
    let isConnected: Bool
    let projection: RemoteSessionNavigationProjectionResult
    let selection: UUID?
    @Binding var sortOrder: RemoteSessionSortOrder
    @Binding var filter: RemoteSessionFilter
    @Binding var search: String
    var registerSearchShortcut = true
    let onSelect: (RemoteChatListItem) -> Void
    let onToggleExpand: (RemoteSessionNavigationRow) -> Void
    let onExpandAll: () -> Void
    let onCollapseAll: () -> Void
    let onNewSession: (() -> Void)?
    let onResumeDraft: (() -> Void)?
    let onRetryHistory: () -> Void
    let onLoadMore: () -> Void
    let onConnectionDetails: () -> Void
    let onSettings: () -> Void
    @ViewBuilder let projectButton: () -> ProjectButton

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
            if let item = projection.rows.first(where: { $0.id == id })?.item {
                select(item)
            }
        })
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = searchPresented || !query.isEmpty
        let showsSections = sortOrder.showsSectionHeaders && query.isEmpty
        let singleMatchItem: RemoteChatListItem? = if !query.isEmpty, projection.directSearchMatchIDs.count == 1,
            let matchID = projection.directSearchMatchIDs.first
        {
            projection.rows.first(where: { $0.id == matchID })?.item
        } else {
            nil
        }

        ScrollViewReader { proxy in
            List(selection: selectedRow) {
                if !filtering {
                    Group {
                        projectButton()
                        if let workspace, let onResumeDraft {
                            RemoteNewChatDraftButton(workspaceID: workspace.workspaceID, action: onResumeDraft)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                    .listRowSeparator(.hidden)
                }

                if showsSections {
                    ForEach(projection.sections) { group in
                        Section {
                            ForEach(group.rows) { row in
                                RemoteSessionRowContent(
                                    row: row,
                                    isSelected: selection == row.id,
                                    showsSelectionBackground: false,
                                    onToggleExpand: { onToggleExpand(row) }
                                )
                                .tag(row.id)
                                .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 6))
                                .listRowSeparator(.hidden)
                            }
                        } header: {
                            RemoteSessionSectionHeader(
                                section: group.section,
                                count: group.rootCount,
                                usesMaterialBackground: false
                            )
                            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                        }
                        .listSectionSeparator(.hidden)
                    }
                } else {
                    ForEach(projection.rows) { row in
                        RemoteSessionRowContent(
                            row: row,
                            isSelected: selection == row.id,
                            showsSelectionBackground: false,
                            onToggleExpand: { onToggleExpand(row) }
                        )
                        .tag(row.id)
                        .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 6))
                        .listRowSeparator(.hidden)
                    }
                }

                if projection.rows.isEmpty {
                    RemoteSessionFilteredEmptyState(
                        query: query,
                        filter: $filter,
                        totalTreeCount: projection.totalTreeCount
                    )
                    .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 8))
                    .listRowSeparator(.hidden)
                }

                if query.isEmpty || hasMore || historyPhase == .loading || historyPhase == .failed {
                    RemoteHistoryFooter(
                        phase: historyPhase,
                        hasWorkspace: workspace != nil,
                        isEmpty: projection.totalTreeCount == 0,
                        isConnected: isConnected,
                        hasMore: hasMore,
                        onRetry: onRetryHistory,
                        onLoadMore: onLoadMore
                    )
                    .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                    .listRowSeparator(.hidden)
                }
            }
            .id(workspace?.workspaceID)
            .listStyle(.plain)
            .remoteCompactList()
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 4) {
                    RemoteSearchField(
                        title: "Search chats",
                        text: $search,
                        focus: $searchPresented,
                        singleMatch: singleMatchItem != nil,
                        registerKeyboardShortcut: registerSearchShortcut
                    ) {
                        searchPresented = false
                        if let singleMatchItem {
                            select(singleMatchItem)
                        }
                    }

                    RemoteSessionControlBar(
                        sortOrder: $sortOrder,
                        filter: $filter,
                        activeCount: projection.activeAndAttentionTreeCount,
                        hasExpandableTrees: projection.hasExpandableTrees,
                        hasCollapsedTrees: projection.hasCollapsedTrees,
                        hasExpandedTrees: projection.hasExpandedTrees,
                        onExpandAll: onExpandAll,
                        onCollapseAll: onCollapseAll
                    )
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 4)
                .background(.background)
            }
            .onChange(of: workspace?.workspaceID) { _, _ in endSearch() }
            .onChange(of: selection, initial: true) { _, id in
                guard let id else { return }
                if !query.isEmpty, !projection.rows.contains(where: { $0.id == id }) { endSearch() }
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

struct RemoteSessionControlBar: View {
    @Binding var sortOrder: RemoteSessionSortOrder
    @Binding var filter: RemoteSessionFilter
    let activeCount: Int
    let hasExpandableTrees: Bool
    let hasCollapsedTrees: Bool
    let hasExpandedTrees: Bool
    let onExpandAll: () -> Void
    let onCollapseAll: () -> Void

    private var isActiveOnly: Bool {
        filter == .activeAndAttention
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                sortMenu
                activeFilterButton
            }
            VStack(alignment: .leading, spacing: 6) {
                sortMenu
                activeFilterButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort Chats", selection: $sortOrder) {
                ForEach(RemoteSessionSortOrder.allCases) { option in
                    Label(option.title, systemImage: option.icon)
                        .tag(option)
                }
            }
            if hasExpandableTrees {
                Divider()
                Button(action: onExpandAll) {
                    Label("Expand All Trees", systemImage: "chevron.down.circle")
                }
                .disabled(!hasCollapsedTrees)

                Button(action: onCollapseAll) {
                    Label("Collapse All Trees", systemImage: "chevron.right.circle")
                }
                .disabled(!hasExpandedTrees)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(sortOrder.shortLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.12), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sort chats, \(sortOrder.title)")
    }

    private var activeFilterButton: some View {
        Button {
            filter = isActiveOnly ? .all : .activeAndAttention
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isActiveOnly || activeCount > 0 ? Color.remoteWarmOrange : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(activeCount > 0 ? "Active · \(activeCount)" : "Active")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(isActiveOnly ? Color.remoteWarmOrange : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                isActiveOnly ? Color.remoteWarmOrange.opacity(0.16) : Color.secondary.opacity(0.12),
                in: Capsule()
            )
            .overlay {
                if isActiveOnly {
                    Capsule()
                        .strokeBorder(Color.remoteWarmOrange.opacity(0.45), lineWidth: 1)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(activeCount > 0 ? "Active filter, \(activeCount) active" : "Active filter")
        .accessibilityValue(isActiveOnly ? "On" : "Off")
        .accessibilityAddTraits(isActiveOnly ? .isSelected : [])
    }
}

struct RemoteSessionSectionHeader: View {
    let section: RemoteSessionNavigationSection
    let count: Int
    let usesMaterialBackground: Bool

    private var accentColor: Color? {
        switch section {
        case .needsAttention: Color.remoteWarmOrange
        case .running: Color.remoteWarmOrange.opacity(0.75)
        case .recent, .completed, .other: nil
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            if let accentColor {
                Circle()
                    .fill(accentColor)
                    .frame(width: 6, height: 6)
            }
            Text(section.title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(section == .needsAttention ? Color.remoteWarmOrange : .secondary)
                .textCase(.uppercase)
                .tracking(0.8)
            Text("\(count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            usesMaterialBackground
                ? AnyShapeStyle(Material.regularMaterial)
                : AnyShapeStyle(BackgroundStyle.background)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(section.title), \(count) \(count == 1 ? "chat" : "chats")")
    }
}

struct RemoteSessionFilteredEmptyState: View {
    let query: String
    @Binding var filter: RemoteSessionFilter
    let totalTreeCount: Int

    @ViewBuilder
    var body: some View {
        if !query.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(filter == .activeAndAttention ? "No matching active chats" : "No matching chats")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                if filter == .activeAndAttention {
                    Button("Search all chats") {
                        filter = .all
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.remoteWarmOrange)
                    .buttonStyle(.borderless)
                    .frame(minHeight: 36, alignment: .leading)
                }
            }
            .padding(.vertical, 8)
        } else if filter == .activeAndAttention, totalTreeCount > 0 {
            VStack(alignment: .leading, spacing: 4) {
                Text("No active chats")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("All \(totalTreeCount) \(totalTreeCount == 1 ? "chat is" : "chats are") idle or completed.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Button("Show all") {
                    filter = .all
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.remoteWarmOrange)
                .buttonStyle(.borderless)
                .frame(minHeight: 36, alignment: .leading)
            }
            .padding(.vertical, 8)
        }
    }
}

/// Shared row presentation used by both iPad `RemoteChatSidebar` and iPhone `RemoteNavigationDrawer`
/// so search matches, collapsed trees, timestamps, status plates, and drafts display consistently.
struct RemoteSessionRowContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let row: RemoteSessionNavigationRow
    let isSelected: Bool
    let showsSelectionBackground: Bool
    var onSelect: (() -> Void)? = nil
    var onToggleExpand: (() -> Void)? = nil

    private var timestampColor: Color {
        switch row.section {
        case .needsAttention, .running: .secondary
        case .recent, .completed, .other: Color.secondary.opacity(0.75)
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if let onSelect {
                Button(action: onSelect) {
                    rowMainContent
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                rowMainContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if row.canToggleExpansion, let onToggleExpand {
                RemoteSessionDisclosureButton(
                    isCollapsed: row.isCollapsed,
                    descendantCount: row.descendantCount,
                    hasHighlightedActivity: row.isCollapsed && (row.unseenDescendantCount > 0 || row.activeDescendantCount > 0),
                    action: onToggleExpand
                )
            }
        }
        .padding(.leading, showsSelectionBackground ? 6 : 0)
        .padding(.trailing, showsSelectionBackground ? 2 : 0)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .background(
            showsSelectionBackground && isSelected ? Color.remoteWarmOrange.opacity(0.14) : .clear,
            in: RoundedRectangle(cornerRadius: 10)
        )
    }

    private var rowMainContent: some View {
        HStack(spacing: 8) {
            RemoteSessionTreeGuides(
                depth: row.depth,
                ancestorHasMoreSiblings: row.ancestorHasMoreSiblings
            )
            RemoteSessionStatusPlate(row: row)
            VStack(alignment: .leading, spacing: 2) {
                if dynamicTypeSize.isAccessibilitySize {
                    Text(row.item.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    RemoteRelativeTimeText(date: row.displayActivityAt, color: timestampColor)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(row.item.title)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        RemoteRelativeTimeText(date: row.displayActivityAt, color: timestampColor)
                            .fixedSize()
                    }
                }
                HStack(spacing: 6) {
                    Text(row.item.detail ?? row.item.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    RemoteDraftIndicator(item: row.item)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(showsSelectionBackground && isSelected ? .isSelected : [])
    }
}

private struct RemoteRelativeTimeText: View {
    let date: Date
    let color: Color

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(RemoteRelativeTimeFormatter.compactString(for: date, relativeTo: context.date))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }
}

private struct RemoteSessionTreeGuides: View {
    let depth: Int
    let ancestorHasMoreSiblings: [Bool]

    private var visibleDepth: Int { min(depth, 4) }

    var body: some View {
        if visibleDepth > 0 {
            HStack(spacing: 0) {
                ForEach(0 ..< visibleDepth, id: \.self) { level in
                    let isOwnLevel = level == visibleDepth - 1
                    let continues = level < ancestorHasMoreSiblings.count && ancestorHasMoreSiblings[level]
                    ZStack {
                        if isOwnLevel {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.primary.opacity(0.18))
                                .frame(width: 1.5, height: 22)
                        } else if continues {
                            Rectangle()
                                .fill(Color.primary.opacity(0.10))
                                .frame(width: 1.5)
                        }
                    }
                    .frame(width: 14)
                }
            }
            .accessibilityHidden(true)
        }
    }
}

private struct RemoteSessionDisclosureButton: View {
    let isCollapsed: Bool
    let descendantCount: Int
    let hasHighlightedActivity: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                Text("\(descendantCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(hasHighlightedActivity ? Color.remoteWarmOrange : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                hasHighlightedActivity ? Color.remoteWarmOrange.opacity(0.16) : Color.secondary.opacity(0.12),
                in: Capsule()
            )
            .overlay {
                if hasHighlightedActivity {
                    Capsule()
                        .strokeBorder(Color.remoteWarmOrange.opacity(0.42), lineWidth: 1)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(
            isCollapsed
                ? "Expand \(descendantCount) nested \(descendantCount == 1 ? "session" : "sessions")"
                : "Collapse \(descendantCount) nested \(descendantCount == 1 ? "session" : "sessions")"
        )
        .accessibilityHint(isCollapsed ? "Shows nested child chats" : "Hides nested child chats")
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

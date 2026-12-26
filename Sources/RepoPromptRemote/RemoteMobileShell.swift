import RepoPromptRemoteProtocol
import SwiftUI
import UIKit

/// Both navigation styles share selection, notification routing and voice scope.
/// Keep the split view mounted while an iPad window changes size so resizing
/// doesn't recreate the conversation, its composer or the workflow draft.
struct RemoteMobileShell: View {
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @Environment(RemotePairingCoordinator.self) private var pairingCoordinator
    @Environment(RemoteNotificationManager.self) private var notificationManager
    @Environment(RemoteComposerDraftStore.self) private var composerDrafts
    @EnvironmentObject private var model: RemoteAppModel
    @EnvironmentObject private var voice: RemoteWorkspaceVoiceController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var widthClass

    @State private var navigation = RemoteNavigationCoordinator()
    @State private var sessionFilter: RemoteSessionFilter = .all
    @State private var treeStateByWorkspace: [String: RemoteSessionTreeState] = [:]
    @State private var sidebarSearchQuery = ""
    @AccessibilityFocusState(for: .voiceOver) private var drawerFocus: RemoteDrawerFocus?
    @AppStorage("RepoPromptRemote.selectedWorkspaceID") private var selectedWorkspaceID: String?
    @AppStorage(RemoteSessionSortOrder.storageKey) private var sessionSortOrder: RemoteSessionSortOrder = .attentionFirst

    private var usesSplitView: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private var selectedWorkspace: RemoteWorkspaceSummary? {
        navigation.selectedWorkspace(in: sessionStore, selectedWorkspaceID: selectedWorkspaceID)
    }

    private var voiceWidgetSelection: WorkspaceVoiceWidgetSelection? {
        guard sessionStore.snapshot != nil else { return nil }
        return .init(workspaceName: selectedWorkspace?.name)
    }

    private var chats: [RemoteChatListItem] {
        guard let workspaceID = selectedWorkspace?.workspaceID else { return [] }
        return sessionStore.chatList(for: workspaceID)
    }

    private var currentTreeState: RemoteSessionTreeState {
        guard let workspaceID = selectedWorkspace?.workspaceID else { return RemoteSessionTreeState() }
        return treeStateByWorkspace[workspaceID] ?? RemoteSessionTreeState()
    }

    private var navigationProjection: RemoteSessionNavigationProjectionResult {
        guard let workspaceID = selectedWorkspace?.workspaceID else { return .empty }
        return sessionStore.navigationProjection(
            for: workspaceID,
            selectedSessionID: navigation.selectedSessionID,
            sortOrder: sessionSortOrder,
            filter: sessionFilter,
            treeState: currentTreeState,
            searchQuery: sidebarSearchQuery,
            collapseTreesByDefault: true
        )
    }

    private var history: RemoteWorkspaceHistory? {
        selectedWorkspace.flatMap { sessionStore.workspaceHistory[$0.workspaceID] }
    }

    private var selectedChat: RemoteChatListItem? {
        guard let selectedSessionID = navigation.selectedSessionID else { return nil }
        return chats.first(where: { $0.id == selectedSessionID })
    }

    private var visibleSessionID: UUID? {
        navigation.visibleSessionID(usesSplitView: usesSplitView, widthClass: widthClass)
    }

    /// The session whose details the title opens; nil while launching a workflow or with no chat selected.
    private var detailsSession: SessionRow? {
        guard !navigation.showingWorkflowLaunch, let selectedSessionID = navigation.selectedSessionID else {
            return nil
        }
        return sessionStore.session(id: selectedSessionID)
    }

    private var isConnected: Bool {
        connectionSupervisor.connectionState == .connected
    }

    /// Single modal `.sheet` binding for the entire shell.
    /// On iPad, `.workspacePicker` is presented as a popover anchored to `RemoteWorkspaceButton`,
    /// still backed by the same `navigation.activeSheet` source of truth so modals never compete.
    private var activeSheetBinding: Binding<RemoteNavigationCoordinator.ActiveSheet?> {
        Binding(
            get: {
                if usesSplitView, navigation.activeSheet == .workspacePicker {
                    return nil
                }
                return navigation.activeSheet
            },
            set: { next in
                if next == nil, usesSplitView, navigation.activeSheet == .workspacePicker {
                    return
                }
                navigation.activeSheet = next
            }
        )
    }

    private var iPadWorkspacePopoverBinding: Binding<Bool> {
        Binding(
            get: { usesSplitView && navigation.activeSheet == .workspacePicker },
            set: { isPresented in
                if isPresented {
                    navigation.presentSheet(.workspacePicker, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
                } else if navigation.activeSheet == .workspacePicker {
                    navigation.activeSheet = nil
                }
            }
        )
    }

    var body: some View {
        Group {
            if usesSplitView {
                splitView
            } else {
                phoneView
            }
        }
        .sheet(item: activeSheetBinding, onDismiss: handleSheetDismissed) { sheet in
            sheetContent(for: sheet)
        }
        .onAppear {
            synchronizeSelection()
            routePendingSessionIfResolvable()
            routeVoiceLaunch()
        }
        .onChange(of: sessionStore.workspaces) { _, _ in
            navigation.reconcileWorkflowLaunch(hasSelectedWorkspace: selectedWorkspace != nil)
            synchronizeSelection()
            routePendingSessionIfResolvable()
            routeVoiceLaunch()
        }
        .onChange(of: sessionStore.sessions) { _, _ in
            synchronizeSelection()
            routePendingSessionIfResolvable()
        }
        .onChange(of: sessionStore.provisionalSessionRoutes) { _, _ in
            synchronizeSelection()
            routePendingSessionIfResolvable()
        }
        .onChange(of: selectedWorkspace?.workspaceID, initial: true) { _, workspaceID in
            sidebarSearchQuery = ""
            navigation.reconcileWorkflowLaunch(hasSelectedWorkspace: workspaceID != nil)
            model.selectHistoryWorkspace(workspaceID)
        }
        .onChange(of: voiceWidgetSelection, initial: true) { _, selection in
            selection?.publishToWidget()
        }
        .onChange(of: history?.entries) { _, _ in
            synchronizeSelection()
            routePendingSessionIfResolvable()
        }
        .onChange(of: history?.phase) { _, _ in
            synchronizeSelection()
            routePendingSessionIfResolvable()
        }
        .onChange(of: notificationManager.pendingSessionID) { _, _ in
            routePendingSessionIfResolvable()
        }
        .onChange(of: visibleSessionID, initial: true) { _, sessionID in
            model.setVisibleSessionID(sessionID)
        }
        .onChange(of: navigation.selectedSessionID) { _, sessionID in
            revealAncestorsIfNeeded(for: sessionID, workspaceID: selectedWorkspace?.workspaceID)
        }
        .onChange(of: detailsSession?.id) { _, id in
            navigation.reconcileDetailsSession(id)
        }
        .onChange(of: widthClass) { oldWidth, newWidth in
            navigation.handleHorizontalSizeClassChange(from: oldWidth, to: newWidth)
        }
        .onChange(of: voice.launchRequestedAt) { _, _ in
            routeVoiceLaunch()
        }
        .onChange(of: connectionSupervisor.connectionState) { _, _ in
            routePendingSessionIfResolvable()
            routeVoiceLaunch()
        }
    }

    @ViewBuilder
    private func sheetContent(for sheet: RemoteNavigationCoordinator.ActiveSheet) -> some View {
        switch sheet {
        case .settings:
            RemoteSettingsView()
                .environmentObject(model)
        case .chatDetails:
            chatDetails(inline: false)
        case .connectionDetails:
            RemoteConnectionDetailsView(onReconnect: model.retryConnection)
        case .workspacePicker:
            workspacePicker
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .voice:
            RemoteWorkspaceVoiceView(selectedWorkspaceID: selectedWorkspace?.workspaceID)
                .environmentObject(voice)
                .environmentObject(model)
        }
    }

    private var splitView: some View {
        @Bindable var bindableNavigation = navigation
        return NavigationSplitView(
            columnVisibility: $bindableNavigation.columns,
            preferredCompactColumn: $bindableNavigation.compactColumn
        ) {
            RemoteChatSidebar(
                workspace: selectedWorkspace,
                historyPhase: history?.phase,
                hasMore: history?.hasMore == true,
                isConnected: isConnected,
                projection: navigationProjection,
                selection: navigation.selectedSessionID,
                sortOrder: $sessionSortOrder,
                filter: $sessionFilter,
                search: $sidebarSearchQuery,
                registerSearchShortcut: navigation.activeSheet == nil,
                onSelect: selectChat,
                onToggleExpand: toggleTreeExpanded,
                onExpandAll: expandAllTrees,
                onCollapseAll: collapseAllTrees,
                onNewSession: widthClass == .compact ? openWorkflowLaunch : nil,
                onResumeDraft: navigation.showingWorkflowLaunch && widthClass == .regular ? nil : openWorkflowLaunch,
                onRetryHistory: model.retryChatList,
                onLoadMore: model.loadMoreChatList,
                onConnectionDetails: {
                    navigation.presentSheet(.connectionDetails, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
                },
                onSettings: {
                    navigation.presentSheet(.settings, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
                }
            ) {
                RemoteWorkspaceButton(
                    workspace: selectedWorkspace,
                    isDisabled: sessionStore.workspaces.isEmpty,
                    action: showProjects
                )
                .popover(isPresented: iPadWorkspacePopoverBinding) {
                    workspacePicker
                        .frame(idealWidth: 420, idealHeight: 540)
                        .presentationCompactAdaptation(.sheet)
                }
            }
            .navigationSplitViewColumnWidth(min: 270, ideal: 320, max: 420)
        } detail: {
            conversation
                .inspector(isPresented: $bindableNavigation.showingInspector) {
                    chatDetails(inline: true)
                        .inspectorColumnWidth(min: 280, ideal: 320, max: 410)
                }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var phoneView: some View {
        conversation
            .disabled(navigation.drawerIsOpen)
            .accessibilityHidden(navigation.drawerIsOpen)
            .background {
                RemoteDrawerEdgeGesture(
                    isEnabled: !navigation.drawerIsOpen && navigation.activeSheet == nil,
                    onDrag: { navigation.drawerDragDistance = $0 },
                    onFinish: { opens in
                        if !navigation.drawerIsOpen {
                            navigation.setDrawerOpen(opens, reduceMotion: reduceMotion)
                        }
                    }
                )
            }
            .overlay {
                RemoteNavigationDrawerOverlay(
                    drawerIsOpen: navigation.drawerIsOpen,
                    allowsCloseGesture: navigation.activeSheet == nil,
                    drawerDragDistance: navigation.drawerDragDistance,
                    drawerCloseDragDistance: navigation.drawerCloseDragDistance,
                    selectedWorkspace: selectedWorkspace,
                    hasWorkspaces: !sessionStore.workspaces.isEmpty,
                    historyPhase: history?.phase,
                    hasMore: history?.hasMore == true,
                    isConnected: isConnected,
                    projection: navigationProjection,
                    selectedSessionID: navigation.selectedSessionID,
                    sortOrder: $sessionSortOrder,
                    filter: $sessionFilter,
                    search: $sidebarSearchQuery,
                    registerSearchShortcut: navigation.drawerIsOpen && navigation.activeSheet == nil,
                    onShowProjects: showProjects,
                    onSelectChat: selectChat,
                    onToggleExpand: toggleTreeExpanded,
                    onExpandAll: expandAllTrees,
                    onCollapseAll: collapseAllTrees,
                    onNewSession: openWorkflowLaunch,
                    onRetryHistory: model.retryChatList,
                    onLoadMore: model.loadMoreChatList,
                    onConnectionDetails: {
                        navigation.presentSheet(.connectionDetails, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
                    },
                    onSettings: {
                        navigation.presentSheet(.settings, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
                    },
                    onClose: { navigation.closeDrawer(reduceMotion: reduceMotion) },
                    onCloseDragChanged: { navigation.drawerCloseDragDistance = $0 },
                    onCloseDragEnded: { shouldClose in
                        if shouldClose {
                            navigation.setDrawerOpen(false, reduceMotion: reduceMotion)
                        } else {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                                navigation.drawerCloseDragDistance = 0
                            }
                        }
                    },
                    drawerFocus: $drawerFocus
                )
            }
            .onChange(of: navigation.drawerIsOpen) { _, open in
                drawerFocus = open ? .closeButton : .openButton
            }
    }

    private var workspacePicker: some View {
        RemoteWorkspacePicker(
            selectedWorkspaceID: selectedWorkspace?.workspaceID,
            onSelectWorkspace: selectWorkspace
        )
        .environmentObject(model)
    }

    @ViewBuilder
    private func chatDetails(inline: Bool) -> some View {
        if let session = detailsSession {
            RemoteChatDetailsView(
                session: session,
                isInlineInspector: inline,
                onSelectSession: { id, workspaceID in
                    selectSession(id: id, workspaceID: workspaceID)
                }
            )
            .environmentObject(model)
        }
    }

    private var conversation: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error = connectionSupervisor.transientError {
                    RemoteErrorBanner(message: error)
                        .padding(.horizontal, 12)
                }
                if navigation.showingWorkflowLaunch, let workspace = selectedWorkspace {
                    RemoteWorkflowLaunchView(
                        workspace: workspace,
                        draft: composerDrafts.draft(workspaceID: workspace.workspaceID),
                        onCancel: { navigation.closeWorkflowLaunch() }
                    )
                    .id(workspace.workspaceID)
                    .environmentObject(model)
                } else if let chat = selectedChat {
                    if chat.isProvisional {
                        MobileProvisionalSessionView(
                            title: chat.title,
                            onRetry: { model.refreshRemoteState() }
                        )
                    } else {
                        RemoteChatView(
                            sessionID: chat.id,
                            workspaceID: chat.workspaceID,
                            title: chat.title,
                            initialRunState: chat.runState
                        )
                        .id(chat.id)
                        .environmentObject(model)
                    }
                } else {
                    MobileProjectEmptyView(
                        workspaceName: selectedWorkspace?.name,
                        historyPhase: history?.phase,
                        hasChats: !chats.isEmpty,
                        isConnected: isConnected,
                        isRecovering: connectionSupervisor.isRecovering,
                        onShowChats: usesSplitView && widthClass == .regular && navigation.columns == .all
                            ? nil
                            : { navigation.openDrawer(usesSplitView: usesSplitView, reduceMotion: reduceMotion) },
                        onRetry: model.retryChatList,
                        onNewSession: openWorkflowLaunch
                    )
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !usesSplitView {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            navigation.openDrawer(usesSplitView: usesSplitView, reduceMotion: reduceMotion)
                        } label: {
                            Image(systemName: "line.3.horizontal")
                                .font(.subheadline.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Open projects and chats")
                        .accessibilityFocused($drawerFocus, equals: .openButton)
                    }
                }
                ToolbarItem(placement: .principal) {
                    Button {
                        navigation.openDetails(
                            hasDetailsSession: detailsSession != nil,
                            usesSplitView: usesSplitView,
                            widthClass: widthClass,
                            reduceMotion: reduceMotion
                        )
                    } label: {
                        RemoteNavigationStatusHeader(
                            title: navigationTitle,
                            status: connectionTitle,
                            color: connectionColor
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(
                        detailsSession == nil ? "Shows connection details" : "Shows chat details and connection"
                    )
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        navigation.openVoiceSheet(usesSplitView: usesSplitView, reduceMotion: reduceMotion)
                    } label: {
                        RemoteVoiceToolbarIcon(isInCall: voice.isInCall)
                    }
                    .accessibilityLabel(voice.isInCall ? "Workspace Voice, active call" : "Workspace Voice")
                    .accessibilityHint(voice.isInCall ? "Opens active voice controls" : "Starts Workspace Voice")
                }
                if usesSplitView, widthClass == .regular, detailsSession != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            navigation.openDetails(
                                hasDetailsSession: true,
                                usesSplitView: usesSplitView,
                                widthClass: widthClass,
                                reduceMotion: reduceMotion
                            )
                        } label: {
                            Label(
                                navigation.showingInspector ? "Hide chat details" : "Chat details",
                                systemImage: "sidebar.right"
                            )
                        }
                        .keyboardShortcut("i", modifiers: [.command, .control])
                    }
                }
                if !navigation.showingWorkflowLaunch {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: openWorkflowLaunch) {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("New session")
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(selectedWorkspace == nil)
                    }
                }
            }
        }
    }

    private var navigationTitle: String {
        if navigation.showingWorkflowLaunch { return "New chat" }
        return selectedChat?.title ?? selectedWorkspace?.name ?? "RepoPrompt Remote"
    }

    private var connectionTitle: String {
        pairingCoordinator.pairingProgress ?? connectionSupervisor.connectionStatusLabel
    }

    private var connectionColor: Color {
        RemoteConnectionStatusStyle.color(
            connectionState: connectionSupervisor.connectionState,
            isRecovering: connectionSupervisor.isRecovering
        )
    }

    private func showProjects() {
        guard !sessionStore.workspaces.isEmpty else { return }
        navigation.presentSheet(.workspacePicker, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
    }

    private func handleSheetDismissed() {
        navigation.completePendingPresentationAfterDismiss(
            connectionState: connectionSupervisor.connectionState,
            voice: voice,
            model: model,
            selectedWorkspace: selectedWorkspace
        )
    }

    private func routeVoiceLaunch() {
        navigation.routeVoiceLaunch(
            connectionState: connectionSupervisor.connectionState,
            voice: voice,
            model: model,
            selectedWorkspace: selectedWorkspace,
            usesSplitView: usesSplitView,
            reduceMotion: reduceMotion
        )
    }

    private func routePendingSessionIfResolvable() {
        let pendingBefore = notificationManager.pendingSessionID
        var workspaceID = selectedWorkspaceID
        navigation.routePendingSessionIfResolvable(
            connectionState: connectionSupervisor.connectionState,
            sessionStore: sessionStore,
            notificationManager: notificationManager,
            selectedWorkspaceID: &workspaceID,
            usesSplitView: usesSplitView,
            reduceMotion: reduceMotion
        )
        if selectedWorkspaceID != workspaceID {
            selectedWorkspaceID = workspaceID
        }
        if let pendingBefore, notificationManager.pendingSessionID == nil {
            revealAncestorsIfNeeded(
                for: pendingBefore,
                workspaceID: workspaceID ?? selectedWorkspace?.workspaceID
            )
        }
    }

    private func synchronizeSelection() {
        var workspaceID = selectedWorkspaceID
        navigation.synchronizeSelection(
            connectionState: connectionSupervisor.connectionState,
            sessionStore: sessionStore,
            notificationManager: notificationManager,
            selectedWorkspaceID: &workspaceID
        )
        if selectedWorkspaceID != workspaceID {
            selectedWorkspaceID = workspaceID
        }
    }

    private func selectWorkspace(_ workspaceID: String) {
        var currentID = selectedWorkspaceID
        navigation.selectWorkspace(
            workspaceID,
            currentWorkspaceID: selectedWorkspace?.workspaceID,
            selectedWorkspaceID: &currentID,
            onRefreshCurrent: model.refreshChatList
        )
        if selectedWorkspaceID != currentID {
            selectedWorkspaceID = currentID
        }
    }

    private func selectChat(_ chat: RemoteChatListItem) {
        var currentID = selectedWorkspaceID
        navigation.selectChat(
            chat,
            selectedWorkspaceID: &currentID,
            usesSplitView: usesSplitView,
            reduceMotion: reduceMotion
        )
        if selectedWorkspaceID != currentID {
            selectedWorkspaceID = currentID
        }
    }

    private func selectSession(id: UUID, workspaceID: String?) {
        var currentID = selectedWorkspaceID
        navigation.selectSession(
            id: id,
            preferredWorkspaceID: workspaceID,
            sessionStore: sessionStore,
            selectedWorkspaceID: &currentID,
            usesSplitView: usesSplitView,
            reduceMotion: reduceMotion
        )
        if selectedWorkspaceID != currentID {
            selectedWorkspaceID = currentID
        }
        revealAncestorsIfNeeded(
            for: id,
            workspaceID: currentID ?? selectedWorkspace?.workspaceID
        )
    }

    private func revealAncestorsIfNeeded(for sessionID: UUID?, workspaceID: String?) {
        guard let sessionID,
              let workspaceID,
              var state = treeStateByWorkspace[workspaceID],
              !state.manuallyCollapsedNodeIDs.isEmpty
        else { return }
        let parentByID = sessionStore.parentByID(for: workspaceID)
        guard state.revealAncestors(of: sessionID, parentByID: parentByID) else { return }
        treeStateByWorkspace[workspaceID] = state
    }

    private func openWorkflowLaunch() {
        navigation.openWorkflowLaunch(
            hasSelectedWorkspace: selectedWorkspace != nil,
            usesSplitView: usesSplitView,
            reduceMotion: reduceMotion
        )
    }

    private func toggleTreeExpanded(_ row: RemoteSessionNavigationRow) {
        guard row.canToggleExpansion, let workspaceID = selectedWorkspace?.workspaceID else { return }
        var state = treeStateByWorkspace[workspaceID] ?? RemoteSessionTreeState()
        state.toggleExpanded(row.id, isCurrentlyExpanded: !row.isCollapsed)
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            treeStateByWorkspace[workspaceID] = state
        }
    }

    private func expandAllTrees() {
        guard let workspaceID = selectedWorkspace?.workspaceID else { return }
        var state = treeStateByWorkspace[workspaceID] ?? RemoteSessionTreeState()
        state.expandAll(parentIDs: navigationProjection.allParentIDs)
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            treeStateByWorkspace[workspaceID] = state
        }
    }

    private func collapseAllTrees() {
        guard let workspaceID = selectedWorkspace?.workspaceID else { return }
        var state = treeStateByWorkspace[workspaceID] ?? RemoteSessionTreeState()
        state.collapseAll(parentIDs: navigationProjection.allParentIDs)
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            treeStateByWorkspace[workspaceID] = state
        }
    }
}

private struct RemoteVoiceToolbarIcon: View {
    let isInCall: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    var body: some View {
        if isInCall {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.remoteSuccess)
                    .frame(width: 7, height: 7)
                    .opacity(reduceMotion ? 1 : (isPulsing ? 0.35 : 1))
                Image(systemName: "waveform")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.remoteWarmOrange, in: Capsule())
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    isPulsing = true
                }
            }
            .onDisappear {
                isPulsing = false
            }
        } else {
            Image(systemName: "waveform")
                .foregroundStyle(Color.remoteWarmOrange)
        }
    }
}

private struct MobileProvisionalSessionView: View {
    let title: String
    let onRetry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "arrow.triangle.2.circlepath")
        } description: {
            Text("The run was accepted. Waiting for the Mac to publish the authoritative session state.")
        } actions: {
            Button("Retry", action: onRetry).buttonStyle(.bordered)
        }
    }
}

private struct MobileProjectEmptyView: View {
    let workspaceName: String?
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let hasChats: Bool
    let isConnected: Bool
    let isRecovering: Bool
    let onShowChats: (() -> Void)?
    let onRetry: () -> Void
    let onNewSession: () -> Void

    var body: some View {
        if isConnected, !hasChats, workspaceName != nil, historyPhase == nil || historyPhase == .loading {
            ProgressView("Loading saved chats…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label(
                    workspaceName ?? "No project selected",
                    systemImage: isConnected ? "bubble.left.and.bubble.right" : "wifi.slash"
                )
            } description: {
                Text(description)
            } actions: {
                if !isConnected {
                    if !isRecovering {
                        Button("Reconnect", action: onRetry).buttonStyle(.borderedProminent)
                    }
                } else if hasChats, let onShowChats {
                    Button("Show chats", action: onShowChats).buttonStyle(.borderedProminent)
                } else if historyPhase == .failed {
                    Button("Retry", action: onRetry).buttonStyle(.borderedProminent)
                } else if workspaceName != nil {
                    Button("New session", action: onNewSession).buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var description: String {
        if !isConnected {
            return isRecovering
                ? "Reconnecting to your Mac to load saved chats…"
                : "Offline. Reconnect to your Mac to load saved chats."
        }
        guard workspaceName != nil else { return "Open a project on your Mac to start a session." }
        if hasChats {
            return onShowChats == nil ? "Choose a chat from the sidebar or start a new session." : "Choose a chat to continue."
        }
        switch historyPhase {
        case .failed?: return "The Mac could not load this project’s saved chats."
        case .limited?: return "Update RepoPrompt on the Mac to see all saved chats."
        default: return "There are no saved chats in this project yet."
        }
    }
}

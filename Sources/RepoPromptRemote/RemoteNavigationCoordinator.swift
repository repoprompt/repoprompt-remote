import Foundation
import Observation
import RepoPromptRemoteProtocol
import SwiftUI

@MainActor @Observable
final class RemoteNavigationCoordinator {
    enum ActiveSheet: Identifiable, Equatable {
        case settings
        case chatDetails
        case connectionDetails
        case workspacePicker
        case voice

        var id: Self { self }
    }

    var activeSheet: ActiveSheet?
    var drawerIsOpen = false
    var drawerDragDistance: CGFloat?
    var drawerCloseDragDistance: CGFloat = 0
    var selectedSessionID: UUID?
    var allowsInitialChatSelection = true
    var showingWorkflowLaunch = false
    var showingInspector = false
    var columns: NavigationSplitViewVisibility = .all
    var compactColumn: NavigationSplitViewColumn = .detail

    @ObservationIgnored private var pendingSheetAfterDismiss: ActiveSheet?
    @ObservationIgnored private var pendingVoiceAutoStart = false
    @ObservationIgnored private var pendingDismissTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLineageSessionID: UUID?

    deinit {
        pendingDismissTask?.cancel()
    }

    func preferredWorkspace(in sessionStore: RemoteSessionStore) -> RemoteWorkspaceSummary? {
        sessionStore.workspaces.first(where: \.isOpen) ?? sessionStore.workspaces.first
    }

    func selectedWorkspace(
        in sessionStore: RemoteSessionStore,
        selectedWorkspaceID: String?
    ) -> RemoteWorkspaceSummary? {
        guard let selectedWorkspaceID else { return preferredWorkspace(in: sessionStore) }
        return sessionStore.workspaces.first(where: { $0.workspaceID == selectedWorkspaceID })
            ?? preferredWorkspace(in: sessionStore)
    }

    func visibleSessionID(usesSplitView: Bool, widthClass: UserInterfaceSizeClass?) -> UUID? {
        if showingWorkflowLaunch { return nil }
        if usesSplitView, widthClass == .compact, compactColumn == .sidebar { return nil }
        return selectedSessionID
    }

    func presentSheet(
        _ sheet: ActiveSheet,
        usesSplitView: Bool,
        reduceMotion: Bool
    ) {
        if drawerIsOpen || drawerDragDistance != nil {
            setDrawerOpen(false, reduceMotion: reduceMotion)
        }
        guard activeSheet != sheet else { return }
        if let current = activeSheet {
            let dismissingPopover = usesSplitView && current == .workspacePicker
            pendingSheetAfterDismiss = sheet
            activeSheet = nil
            if dismissingPopover {
                schedulePopoverDismissFallback { [weak self] in
                    self?.flushPendingSheet()
                }
            }
        } else {
            activeSheet = sheet
        }
    }

    func dismissSheet() {
        pendingDismissTask?.cancel()
        pendingDismissTask = nil
        pendingSheetAfterDismiss = nil
        pendingVoiceAutoStart = false
        activeSheet = nil
    }

    func openVoiceSheet(usesSplitView: Bool, reduceMotion: Bool) {
        presentSheet(.voice, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
    }

    /// Dismiss any active sheet and close the drawer cleanly BEFORE starting
    /// the mic/WebRTC voice call and presenting the `.voice` sheet, so UIKit
    /// never rejects the voice sheet while audio goes live silently behind another sheet.
    func routeVoiceLaunch(
        connectionState: RemoteAppModel.ConnectionState,
        voice: RemoteWorkspaceVoiceController,
        model: RemoteAppModel,
        selectedWorkspace: RemoteWorkspaceSummary?,
        usesSplitView: Bool,
        reduceMotion: Bool
    ) {
        guard connectionState == .connected, voice.consumeLaunchRequest() else { return }

        if drawerIsOpen || drawerDragDistance != nil {
            setDrawerOpen(false, reduceMotion: reduceMotion)
        }

        if activeSheet == .voice {
            startVoiceIfAvailable(voice: voice, model: model, selectedWorkspace: selectedWorkspace)
            return
        }

        if let current = activeSheet {
            let dismissingPopover = usesSplitView && current == .workspacePicker
            pendingSheetAfterDismiss = .voice
            pendingVoiceAutoStart = true
            activeSheet = nil
            if dismissingPopover {
                schedulePopoverDismissFallback { [weak self, weak model, weak voice] in
                    guard let self, let model, let voice else { return }
                    let liveWorkspace = self.selectedWorkspace(
                        in: model.sessionStore,
                        selectedWorkspaceID: selectedWorkspace?.workspaceID
                    )
                    self.completePendingPresentationAfterDismiss(
                        connectionState: model.connectionState,
                        voice: voice,
                        model: model,
                        selectedWorkspace: liveWorkspace
                    )
                }
            }
            return
        }

        activeSheet = .voice
        startVoiceIfAvailable(voice: voice, model: model, selectedWorkspace: selectedWorkspace)
    }

    func completePendingPresentationAfterDismiss(
        connectionState: RemoteAppModel.ConnectionState,
        voice: RemoteWorkspaceVoiceController,
        model: RemoteAppModel,
        selectedWorkspace: RemoteWorkspaceSummary?
    ) {
        pendingDismissTask?.cancel()
        pendingDismissTask = nil

        guard let nextSheet = pendingSheetAfterDismiss else { return }
        let shouldAutoStartVoice = pendingVoiceAutoStart
        pendingSheetAfterDismiss = nil
        pendingVoiceAutoStart = false

        if nextSheet == .voice, shouldAutoStartVoice {
            guard connectionState == .connected else { return }
            activeSheet = .voice
            startVoiceIfAvailable(voice: voice, model: model, selectedWorkspace: selectedWorkspace)
        } else {
            activeSheet = nextSheet
        }
    }

    /// Do NOT consume `pendingSessionID` before `workspaceHistory` finishes loading
    /// (or while disconnected/loading), so `synchronizeSelection()` cannot wipe out
    /// the target session before its chat list row is available.
    func routePendingSessionIfResolvable(
        connectionState: RemoteAppModel.ConnectionState,
        sessionStore: RemoteSessionStore,
        notificationManager: RemoteNotificationManager,
        selectedWorkspaceID: inout String?,
        usesSplitView: Bool,
        reduceMotion: Bool
    ) {
        guard connectionState == .connected,
              let pendingID = notificationManager.pendingSessionID,
              let workspaceID = sessionStore.workspaceID(forPendingSessionID: pendingID)
        else { return }

        if selectedWorkspaceID != workspaceID {
            allowsInitialChatSelection = false
            showingWorkflowLaunch = false
            selectedWorkspaceID = workspaceID
        }

        let historyPhase = sessionStore.workspaceHistory[workspaceID]?.phase
        let historyFinished = historyPhase == .loaded || historyPhase == .limited || historyPhase == .failed
        let isProvisional = sessionStore.provisionalSessionRoutes[pendingID] != nil
        let isInChatList = sessionStore.chatList(for: workspaceID).contains(where: { $0.id == pendingID })

        guard isInChatList, historyFinished || isProvisional else { return }

        showingWorkflowLaunch = false
        allowsInitialChatSelection = false
        pendingLineageSessionID = nil
        selectedWorkspaceID = workspaceID
        selectedSessionID = pendingID
        if activeSheet == .workspacePicker {
            activeSheet = nil
        }
        revealConversation(usesSplitView: usesSplitView, reduceMotion: reduceMotion)
        _ = notificationManager.consumePendingSessionID()
    }

    func synchronizeSelection(
        connectionState: RemoteAppModel.ConnectionState,
        sessionStore: RemoteSessionStore,
        notificationManager: RemoteNotificationManager,
        selectedWorkspaceID: inout String?
    ) {
        let workspace = selectedWorkspace(in: sessionStore, selectedWorkspaceID: selectedWorkspaceID)
        if let workspace {
            selectedWorkspaceID = workspace.workspaceID
        } else if showingWorkflowLaunch {
            showingWorkflowLaunch = false
        }

        let availableChats = workspace.map { sessionStore.chatList(for: $0.workspaceID) } ?? []
        let availableIDs = availableChats.map(\.id)
        let historyPhase = workspace.flatMap { sessionStore.workspaceHistory[$0.workspaceID]?.phase }
        let isHistoryPending = connectionState == .connected && (historyPhase == nil || historyPhase == .loading)

        if let pendingLineageID = pendingLineageSessionID, selectedSessionID == pendingLineageID {
            if availableIDs.contains(pendingLineageID) {
                pendingLineageSessionID = nil
            } else if isHistoryPending {
                return
            } else {
                pendingLineageSessionID = nil
            }
        }

        if let pendingNotificationID = notificationManager.pendingSessionID,
           selectedSessionID == pendingNotificationID,
           isHistoryPending
        {
            return
        }

        selectedSessionID = RemoteSessionNavigationProjection.selectionID(
            current: selectedSessionID,
            chatIDs: availableIDs,
            allowsInitialSelection: allowsInitialChatSelection && !drawerIsOpen && !showingWorkflowLaunch
        )
        if selectedSessionID != nil {
            allowsInitialChatSelection = false
        }
    }

    func reconcileWorkflowLaunch(hasSelectedWorkspace: Bool) {
        if !hasSelectedWorkspace, showingWorkflowLaunch {
            showingWorkflowLaunch = false
        }
    }

    func handleHorizontalSizeClassChange(
        from oldWidth: UserInterfaceSizeClass?,
        to newWidth: UserInterfaceSizeClass?
    ) {
        if newWidth == .compact {
            // Keep the conversation in place as the window collapses.
            showingInspector = false
        } else if oldWidth == .compact, newWidth == .regular {
            // Prevent both the modal chat details sheet and inline inspector from showing together.
            if activeSheet == .chatDetails {
                activeSheet = nil
            }
        }
    }

    func reconcileDetailsSession(_ detailsSessionID: UUID?) {
        if detailsSessionID == nil {
            if activeSheet == .chatDetails {
                activeSheet = nil
            }
            showingInspector = false
        }
    }

    func selectWorkspace(
        _ workspaceID: String,
        currentWorkspaceID: String?,
        selectedWorkspaceID: inout String?,
        onRefreshCurrent: () -> Void
    ) {
        if currentWorkspaceID == workspaceID {
            onRefreshCurrent()
            return
        }
        allowsInitialChatSelection = false
        pendingLineageSessionID = nil
        selectedWorkspaceID = workspaceID
        showingWorkflowLaunch = false
        selectedSessionID = nil
    }

    func selectChat(
        _ chat: RemoteChatListItem,
        selectedWorkspaceID: inout String?,
        usesSplitView: Bool,
        reduceMotion: Bool
    ) {
        allowsInitialChatSelection = false
        pendingLineageSessionID = nil
        selectedWorkspaceID = chat.workspaceID
        selectedSessionID = chat.id
        showingWorkflowLaunch = false
        revealConversation(usesSplitView: usesSplitView, reduceMotion: reduceMotion)
    }

    func selectSession(
        id: UUID,
        preferredWorkspaceID: String? = nil,
        sessionStore: RemoteSessionStore,
        selectedWorkspaceID: inout String?,
        usesSplitView: Bool,
        reduceMotion: Bool
    ) {
        let resolvedWorkspaceID: String? = preferredWorkspaceID
            ?? sessionStore.session(id: id)?.workspaceID
            ?? sessionStore.provisionalSessionRoutes[id]?.workspaceID
            ?? sessionStore.workspaceHistory.first(where: { $0.value.entries.contains(where: { $0.id == id }) })?.key
            ?? selectedWorkspaceID

        guard let targetWorkspaceID = resolvedWorkspaceID else { return }

        if let chat = sessionStore.chatList(for: targetWorkspaceID).first(where: { $0.id == id }) {
            selectChat(
                chat,
                selectedWorkspaceID: &selectedWorkspaceID,
                usesSplitView: usesSplitView,
                reduceMotion: reduceMotion
            )
            return
        }

        // Cross-workspace lineage target whose history has not been loaded yet:
        // switch workspace and hold the target selection until history finishes loading.
        allowsInitialChatSelection = false
        showingWorkflowLaunch = false
        selectedWorkspaceID = targetWorkspaceID
        selectedSessionID = id
        pendingLineageSessionID = id
        revealConversation(usesSplitView: usesSplitView, reduceMotion: reduceMotion)
    }

    func openWorkflowLaunch(
        hasSelectedWorkspace: Bool,
        usesSplitView: Bool,
        reduceMotion: Bool
    ) {
        guard hasSelectedWorkspace else { return }
        showingWorkflowLaunch = true
        revealConversation(usesSplitView: usesSplitView, reduceMotion: reduceMotion)
    }

    func closeWorkflowLaunch() {
        showingWorkflowLaunch = false
    }

    func openDetails(
        hasDetailsSession: Bool,
        usesSplitView: Bool,
        widthClass: UserInterfaceSizeClass?,
        reduceMotion: Bool
    ) {
        if !hasDetailsSession {
            presentSheet(.connectionDetails, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
        } else if usesSplitView && widthClass == .regular {
            showingInspector.toggle()
        } else {
            presentSheet(.chatDetails, usesSplitView: usesSplitView, reduceMotion: reduceMotion)
        }
    }

    func openDrawer(usesSplitView: Bool, reduceMotion: Bool) {
        if usesSplitView {
            columns = .all
            compactColumn = .sidebar
        } else {
            setDrawerOpen(true, reduceMotion: reduceMotion)
        }
    }

    func closeDrawer(reduceMotion: Bool) {
        setDrawerOpen(false, reduceMotion: reduceMotion)
    }

    func setDrawerOpen(_ open: Bool, reduceMotion: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            drawerIsOpen = open
            drawerDragDistance = nil
            drawerCloseDragDistance = 0
        }
    }

    func revealConversation(usesSplitView: Bool, reduceMotion: Bool) {
        if usesSplitView {
            compactColumn = .detail
        } else {
            closeDrawer(reduceMotion: reduceMotion)
        }
    }

    private func flushPendingSheet() {
        pendingDismissTask?.cancel()
        pendingDismissTask = nil
        guard let nextSheet = pendingSheetAfterDismiss else { return }
        pendingSheetAfterDismiss = nil
        pendingVoiceAutoStart = false
        activeSheet = nextSheet
    }

    private func schedulePopoverDismissFallback(_ action: @escaping @MainActor () -> Void) {
        pendingDismissTask?.cancel()
        pendingDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            action()
        }
    }

    private func resolvedVoiceScope(
        voice: RemoteWorkspaceVoiceController,
        selectedWorkspace: RemoteWorkspaceSummary?
    ) -> RemoteWorkspaceVoiceController.Scope? {
        voice.isInCall ? voice.scope : selectedWorkspace.flatMap(RemoteWorkspaceVoiceController.Scope.init)
    }

    private func startVoiceIfAvailable(
        voice: RemoteWorkspaceVoiceController,
        model: RemoteAppModel,
        selectedWorkspace: RemoteWorkspaceSummary?
    ) {
        guard !voice.isInCall,
              let scope = resolvedVoiceScope(voice: voice, selectedWorkspace: selectedWorkspace),
              model.workspaceVoiceUnavailableReason(for: scope.id) == nil
        else { return }
        voice.start(in: scope, model: model, offerContinuation: true)
    }
}

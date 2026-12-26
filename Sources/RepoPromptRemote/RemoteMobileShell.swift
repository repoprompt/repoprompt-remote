import SwiftUI
import UIKit
import RepoPromptRemoteProtocol

/// Both navigation styles share selection, notification routing and voice scope.
/// Keep the split view mounted while an iPad window changes size so resizing
/// doesn't recreate the conversation, its composer or the workflow draft.
struct RemoteMobileShell: View {
    private struct WorkspaceChoices: Identifiable {
        let id = UUID()
        let workspaces: [RemoteWorkspaceSummary]
    }

    private struct VoiceSheet: Identifiable {
        let id = UUID()
        let scope: RemoteWorkspaceVoiceController.Scope?
    }

    @EnvironmentObject private var model: RemoteAppModel
    @EnvironmentObject private var voice: RemoteWorkspaceVoiceController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @AccessibilityFocusState(for: .voiceOver) private var drawerFocus: RemoteDrawerFocus?
    @State private var drawerIsOpen = false
    @State private var drawerDragDistance: CGFloat?
    @State private var workspaceChoices: WorkspaceChoices?
    @AppStorage("RepoPromptRemote.selectedWorkspaceID") private var selectedWorkspaceID: String?
    @State private var selectedSessionID: UUID?
    @State private var allowsInitialChatSelection = true
    @State private var showingWorkflowLaunch = false
    @State private var showingSettings = false
    @State private var showingChatDetails = false
    @State private var showingInspector = false
    @State private var showingConnectionDetails = false
    @State private var voiceSheet: VoiceSheet?

    private var preferredWorkspace: RemoteWorkspaceSummary? {
        model.workspaces.first(where: \.isOpen) ?? model.workspaces.first
    }

    private var selectedWorkspace: RemoteWorkspaceSummary? {
        guard let selectedWorkspaceID else { return preferredWorkspace }
        return model.workspaces.first(where: { $0.workspaceID == selectedWorkspaceID }) ?? preferredWorkspace
    }

    private var voiceWidgetSelection: WorkspaceVoiceWidgetSelection? {
        guard model.snapshot != nil else { return nil }
        return .init(workspaceName: selectedWorkspace?.name)
    }

    private var chats: [RemoteChatListItem] {
        guard let workspaceID = selectedWorkspace?.workspaceID else { return [] }
        return model.chatList(for: workspaceID)
    }

    private var navigationRows: [RemoteSessionNavigationRow] {
        guard let workspaceID = selectedWorkspace?.workspaceID else { return [] }
        return model.navigationRows(for: workspaceID, selectedSessionID: selectedSessionID)
    }

    private var history: RemoteWorkspaceHistory? {
        selectedWorkspace.flatMap { model.workspaceHistory[$0.workspaceID] }
    }

    private var selectedChat: RemoteChatListItem? {
        guard let selectedSessionID else { return nil }
        return chats.first(where: { $0.id == selectedSessionID })
    }

    private var usesSplitView: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private var visibleSessionID: UUID? {
        if showingWorkflowLaunch { return nil }
        if usesSplitView, widthClass == .compact, compactColumn == .sidebar { return nil }
        return selectedSessionID
    }

    var body: some View {
        Group {
            if usesSplitView {
                splitView
            } else {
                phoneView
            }
        }
        .sheet(isPresented: $showingChatDetails) { chatDetails(inline: false) }
        .sheet(isPresented: $showingSettings) {
            PermissionsView().environmentObject(model)
        }
        .sheet(isPresented: $showingConnectionDetails) {
            RemoteConnectionDetailsView()
                .environmentObject(model)
                .presentationDetents([.height(RemoteConnectionDetailsView.compactHeight), .medium])
        }
        .sheet(item: $voiceSheet) { sheet in
            RemoteWorkspaceVoiceView(scope: sheet.scope)
                .environmentObject(voice)
                .environmentObject(model)
        }
        .onAppear {
            synchronizeSelection()
            routePendingSessionIfResolvable()
            routeVoiceLaunch()
        }
        .onChange(of: model.workspaces) { _, _ in
            synchronizeSelection()
            routePendingSessionIfResolvable()
            routeVoiceLaunch()
        }
        .onChange(of: model.sessions) { _, _ in
            synchronizeSelection()
            routePendingSessionIfResolvable()
        }
        .onChange(of: selectedWorkspace?.workspaceID, initial: true) { _, workspaceID in
            model.selectHistoryWorkspace(workspaceID)
        }
        .onChange(of: voiceWidgetSelection, initial: true) { _, selection in
            selection?.publishToWidget()
        }
        .onChange(of: history?.entries) { _, _ in
            synchronizeSelection()
            routePendingSessionIfResolvable()
        }
        .onChange(of: model.pendingSessionID) { _, _ in
            routePendingSessionIfResolvable()
        }
        .onChange(of: visibleSessionID, initial: true) { _, sessionID in
            model.setVisibleSessionID(sessionID)
        }
        .onChange(of: detailsSession?.id) { _, id in
            if id == nil {
                showingChatDetails = false
                showingInspector = false
            }
        }
        .onChange(of: widthClass) { _, width in
            // Keep the conversation in place as the window collapses.
            if width == .compact { showingInspector = false }
        }
        .onChange(of: voice.launchRequestedAt) { _, _ in routeVoiceLaunch() }
        .onChange(of: model.connectionState) { _, _ in routeVoiceLaunch() }
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            RemoteChatSidebar(
                workspace: selectedWorkspace,
                historyPhase: history?.phase,
                rows: navigationRows,
                selection: visibleSessionID,
                onSelect: selectChat,
                onNewSession: widthClass == .compact ? openWorkflowLaunch : nil,
                onResumeDraft: showingWorkflowLaunch && widthClass == .regular ? nil : openWorkflowLaunch,
                onSettings: { showingSettings = true }
            ) {
                RemoteWorkspaceButton(workspace: selectedWorkspace, action: showProjects)
                    .popover(item: $workspaceChoices) { choices in
                        workspacePicker(choices)
                            .frame(idealWidth: 420, idealHeight: 540)
                            .presentationCompactAdaptation(.sheet)
                    }
            }
            .navigationSplitViewColumnWidth(min: 270, ideal: 320, max: 420)
        } detail: {
            conversation
                .inspector(isPresented: $showingInspector) {
                    chatDetails(inline: true)
                        .inspectorColumnWidth(min: 280, ideal: 320, max: 410)
                }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var phoneView: some View {
        conversation
            .disabled(drawerIsOpen)
            .accessibilityHidden(drawerIsOpen)
            .background {
                RemoteDrawerEdgeGesture(
                    isEnabled: !drawerIsOpen && workspaceChoices == nil && !showingSettings
                        && !showingChatDetails && !showingConnectionDetails && voiceSheet == nil,
                    onDrag: { drawerDragDistance = $0 },
                    onFinish: { opens in
                        if !drawerIsOpen { setDrawerOpen(opens) }
                    }
                )
            }
            .overlay { drawerOverlay }
            .onChange(of: drawerIsOpen) { _, open in
                drawerFocus = open ? .closeButton : .openButton
            }
            .sheet(item: $workspaceChoices) { choices in
                workspacePicker(choices)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
    }

    private func workspacePicker(_ choices: WorkspaceChoices) -> some View {
        RemoteWorkspacePicker(
            workspaces: choices.workspaces,
            selectedWorkspaceID: selectedWorkspace?.workspaceID,
            onSelectWorkspace: selectWorkspace
        )
    }

    @ViewBuilder
    private func chatDetails(inline: Bool) -> some View {
        if let session = detailsSession {
            RemoteChatDetailsView(
                session: session,
                isInlineInspector: inline,
                onSelectSession: selectSession(id:)
            )
        }
    }

    private var conversation: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error = model.transientError {
                    RemoteErrorBanner(message: error)
                        .padding(.horizontal, 12)
                }
                if showingWorkflowLaunch, let workspace = selectedWorkspace {
                    RemoteWorkflowLaunchView(
                        workspace: workspace,
                        draft: model.composerDrafts.draft(workspaceID: workspace.workspaceID),
                        onCancel: closeWorkflowLaunch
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
                        onShowChats: usesSplitView && widthClass == .regular && columns == .all ? nil : openDrawer,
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
                        Button(action: openDrawer) {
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
                    Button(action: openDetails) {
                        RemoteNavigationStatusHeader(
                            title: navigationTitle,
                            status: connectionTitle,
                            color: connectionColor
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(detailsSession == nil ? "Shows connection details" : "Shows chat details and connection")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: showVoice) {
                        Image(systemName: "waveform")
                            .foregroundStyle(Color.remoteWarmOrange)
                    }
                    .accessibilityLabel(voice.isInCall ? "Open voice controls" : "Workspace Voice")
                }
                if usesSplitView, widthClass == .regular, detailsSession != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: openDetails) {
                            Label(showingInspector ? "Hide chat details" : "Chat details", systemImage: "sidebar.right")
                        }
                        .keyboardShortcut("i", modifiers: [.command, .control])
                    }
                }
                if !showingWorkflowLaunch {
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

    private func showVoice() {
        let scope = voice.isInCall ? voice.scope : selectedWorkspace.flatMap(RemoteWorkspaceVoiceController.Scope.init)
        voiceSheet = VoiceSheet(scope: scope)
    }

    private func routeVoiceLaunch() {
        guard model.connectionState == .connected, voice.consumeLaunchRequest() else { return }
        showVoice()
        guard !voice.isInCall, let scope = voiceSheet?.scope,
              model.workspaceVoiceUnavailableReason(for: scope.id) == nil else { return }
        voice.start(in: scope, model: model)
    }

    private var drawerOverlay: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, RemoteDrawerDrag.maximumWidth)
            let offset = drawerIsOpen ? width : RemoteDrawerDrag.offset(distance: drawerDragDistance ?? 0, width: width)
            ZStack {
                if width > 0, drawerIsOpen || drawerDragDistance != nil {
                    Color.black.opacity(0.28 * (offset / width))
                        .ignoresSafeArea()
                        .accessibilityHidden(true)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: closeDrawer)
                        .transition(.opacity)

                    RemoteNavigationDrawer(
                        selectedWorkspace: selectedWorkspace,
                        historyPhase: history?.phase,
                        rows: navigationRows,
                        selectedSessionID: visibleSessionID,
                        onShowProjects: showProjects,
                        onSelectChat: selectChat,
                        onNewSession: openWorkflowLaunch,
                        onSettings: {
                            closeDrawer()
                            showingSettings = true
                        },
                        onClose: closeDrawer,
                        drawerFocus: $drawerFocus
                    )
                    .environmentObject(model)
                    .frame(width: width)
                    .position(x: offset - width / 2, y: geometry.size.height / 2)
                    .transition(.offset(x: -offset))
                    .accessibilityHidden(!drawerIsOpen)
                    .accessibilityAction(.escape, closeDrawer)
                }
            }
        }
        .allowsHitTesting(drawerIsOpen)
    }

    private var navigationTitle: String {
        if showingWorkflowLaunch { return "New chat" }
        return selectedChat?.title ?? selectedWorkspace?.name ?? "RepoPrompt Remote"
    }

    private func showProjects() {
        let workspaces = model.workspaces
        guard !workspaces.isEmpty else { return }
        workspaceChoices = WorkspaceChoices(workspaces: workspaces)
    }

    private func routePendingSessionIfResolvable() {
        guard let pendingID = model.pendingSessionID,
              let workspaceID = model.workspaceID(forPendingSessionID: pendingID)
        else { return }
        showingWorkflowLaunch = false
        allowsInitialChatSelection = false
        selectedWorkspaceID = workspaceID
        selectedSessionID = pendingID
        workspaceChoices = nil
        revealConversation()
        _ = model.consumePendingSessionID()
    }

    private func synchronizeSelection() {
        let workspace = selectedWorkspace ?? preferredWorkspace
        if let workspace { selectedWorkspaceID = workspace.workspaceID }
        let availableChats = workspace.map { model.chatList(for: $0.workspaceID) } ?? []
        selectedSessionID = RemoteSessionNavigationProjection.selectionID(
            current: selectedSessionID,
            chatIDs: availableChats.map(\.id),
            allowsInitialSelection: allowsInitialChatSelection && !drawerIsOpen && !showingWorkflowLaunch
        )
        if selectedSessionID != nil { allowsInitialChatSelection = false }
    }

    private func selectWorkspace(_ workspaceID: String) {
        if selectedWorkspace?.workspaceID == workspaceID {
            model.refreshChatList()
            return
        }
        allowsInitialChatSelection = false
        selectedWorkspaceID = workspaceID
        showingWorkflowLaunch = false
        selectedSessionID = nil
    }

    private func selectChat(_ chat: RemoteChatListItem) {
        allowsInitialChatSelection = false
        selectedWorkspaceID = chat.workspaceID
        selectedSessionID = chat.id
        showingWorkflowLaunch = false
        revealConversation()
    }

    private func selectSession(id: UUID) {
        guard let chat = chats.first(where: { $0.id == id }) else { return }
        selectChat(chat)
    }

    private func openWorkflowLaunch() {
        guard selectedWorkspace != nil else { return }
        showingWorkflowLaunch = true
        revealConversation()
    }

    private func closeWorkflowLaunch() {
        showingWorkflowLaunch = false
    }

    /// The session whose details the title opens; nil while launching a workflow or with no chat selected.
    private var detailsSession: SessionRow? {
        guard !showingWorkflowLaunch else { return nil }
        return model.sessions.first(where: { $0.id == selectedSessionID })
    }

    private func openDetails() {
        if detailsSession == nil {
            showingConnectionDetails = true
        } else if usesSplitView && widthClass == .regular {
            showingInspector.toggle()
        } else {
            showingChatDetails = true
        }
    }

    private func openDrawer() {
        if usesSplitView {
            columns = .all
            compactColumn = .sidebar
        } else {
            setDrawerOpen(true)
        }
    }

    private func revealConversation() {
        if usesSplitView {
            compactColumn = .detail
        } else {
            closeDrawer()
        }
    }

    private func closeDrawer() { setDrawerOpen(false) }

    private func setDrawerOpen(_ open: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            drawerIsOpen = open
            drawerDragDistance = nil
        }
    }

    private var connectionTitle: String {
        model.pairingProgress ?? model.connectionStatusLabel
    }

    private var connectionColor: Color {
        if model.connectionState == .connected { return .green }
        if model.isRecovering { return .yellow }
        return .red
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

enum RemoteDrawerDrag {
    static let maximumWidth: CGFloat = 350
    static let activationWidth: CGFloat = 72

    static func offset(distance: CGFloat, width: CGFloat) -> CGFloat {
        min(max(distance, 0), width)
    }

    static func shouldOpen(distance: CGFloat, verticalDistance: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= 12, distance > abs(verticalDistance) else { return false }
        let projectedDistance = distance + velocity * 0.12
        return projectedDistance >= min(width * 0.22, 64)
    }
}

/// Observe a pan from the leading part of the content without covering it with a hit target.
private struct RemoteDrawerEdgeGesture: UIViewRepresentable {
    let isEnabled: Bool
    let onDrag: (CGFloat) -> Void
    let onFinish: (Bool) -> Void

    func makeUIView(context: Context) -> EdgeGestureView {
        let view = EdgeGestureView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: EdgeGestureView, context: Context) {
        view.onDrag = onDrag
        view.onFinish = onFinish
        view.pan.isEnabled = isEnabled
    }

    static func dismantleUIView(_ view: EdgeGestureView, coordinator: ()) {
        view.detach()
    }

    final class EdgeGestureView: UIView, UIGestureRecognizerDelegate {
        var onDrag: ((CGFloat) -> Void)?
        var onFinish: ((Bool) -> Void)?
        lazy var pan: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.maximumNumberOfTouches = 1
            recognizer.delegate = self
            return recognizer
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            var responder = next
            while let candidate = responder {
                if let controller = candidate as? UIViewController {
                    controller.viewIfLoaded?.addGestureRecognizer(pan)
                    return
                }
                responder = candidate.next
            }
        }

        func detach() {
            pan.view?.removeGestureRecognizer(pan)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let point = touch.location(in: self)
            guard bounds.contains(point), point.x < RemoteDrawerDrag.activationWidth else { return false }
            var hitView = touch.view
            while let view = hitView, view !== gestureRecognizer.view {
                if view is UITextField || (view as? UITextView)?.isEditable == true { return false }
                if let scrollView = view as? UIScrollView, scrollsHorizontally(scrollView) { return false }
                hitView = view.superview
            }
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let translation = pan.translation(in: pan.view)
            return translation.x > abs(translation.y)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Let the drawer claim a rightward pull before the transcript claims a vertical scroll.
            guard let scrollView = otherGestureRecognizer.view as? UIScrollView else { return false }
            return otherGestureRecognizer === scrollView.panGestureRecognizer && !scrollsHorizontally(scrollView)
        }

        private func scrollsHorizontally(_ scrollView: UIScrollView) -> Bool {
            let inset = scrollView.adjustedContentInset
            return scrollView.isScrollEnabled && (scrollView.alwaysBounceHorizontal
                || scrollView.contentSize.width + inset.left + inset.right > scrollView.bounds.width + 1)
        }

        @objc private func handlePan(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            let translation = recognizer.translation(in: recognizer.view)
            switch recognizer.state {
            case .began, .changed:
                onDrag?(translation.x)
            case .ended:
                onFinish?(RemoteDrawerDrag.shouldOpen(
                    distance: translation.x,
                    verticalDistance: translation.y,
                    velocity: recognizer.velocity(in: recognizer.view).x,
                    width: min(bounds.width, RemoteDrawerDrag.maximumWidth)
                ))
            case .cancelled, .failed:
                onFinish?(false)
            default:
                break
            }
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
    let onShowChats: (() -> Void)?
    let onRetry: () -> Void
    let onNewSession: () -> Void

    var body: some View {
        if !hasChats, workspaceName != nil, historyPhase == nil || historyPhase == .loading {
            ProgressView("Loading saved chats…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label(workspaceName ?? "No project selected", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text(description)
            } actions: {
                if hasChats, let onShowChats {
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

private enum RemoteDrawerFocus: Hashable {
    case openButton
    case closeButton
}

private struct RemoteNavigationDrawer: View {
    let selectedWorkspace: RemoteWorkspaceSummary?
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let rows: [RemoteSessionNavigationRow]
    let selectedSessionID: UUID?
    let onShowProjects: () -> Void
    let onSelectChat: (RemoteChatListItem) -> Void
    let onNewSession: () -> Void
    let onSettings: () -> Void
    let onClose: () -> Void
    let drawerFocus: AccessibilityFocusState<RemoteDrawerFocus?>.Binding
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? rows : rows.filter { $0.matches(query) }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Workspace")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(1.2)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.bold))
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Close navigation")
                .accessibilityFocused(drawerFocus, equals: .closeButton)
            }
            .padding(.horizontal, 4)

            if !searchFocused {
                RemoteWorkspaceButton(workspace: selectedWorkspace, action: onShowProjects)
            }

            HStack(spacing: 6) {
                RemoteSearchField(
                    title: "Search chats", text: $search, focus: $searchFocused,
                    singleMatch: !query.isEmpty && matches.count == 1
                ) {
                    searchFocused = false
                    if !query.isEmpty, matches.count == 1, let match = matches.first {
                        onSelectChat(match.item)
                    }
                }

                Button(action: onNewSession) {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("New session")
                .disabled(selectedWorkspace == nil)
            }
            .padding(.bottom, 2)

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    if query.isEmpty, let workspace = selectedWorkspace {
                        RemoteNewChatDraftButton(workspaceID: workspace.workspaceID, action: onNewSession)
                            .padding(.horizontal, 5)
                    }
                    ForEach(matches) { row in
                        Button { onSelectChat(row.item) } label: {
                            MobileSessionDrawerRow(row: row, isSelected: selectedSessionID == row.id)
                        }
                        .buttonStyle(.plain)
                    }

                    if matches.isEmpty, !query.isEmpty {
                        Text("No matches").font(.footnote).foregroundStyle(.secondary)
                    }
                    RemoteHistoryFooter(phase: historyPhase, hasWorkspace: selectedWorkspace != nil, isEmpty: rows.isEmpty)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .id(selectedWorkspace?.workspaceID)
            .onChange(of: selectedWorkspace?.workspaceID) { _, _ in search = "" }

            if !searchFocused {
                Spacer(minLength: 0)
                RemoteNavigationFooter(onSettings: onSettings)
            }
        }
        .padding(.top, 4)
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial)
        .shadow(color: .black.opacity(0.18), radius: 24, x: 10, y: 0)
    }
}

struct RemoteConnectionDetailsView: View {
    static let compactHeight: CGFloat = 190

    @EnvironmentObject private var model: RemoteAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.snapshot?.desktop.displayName ?? "Paired Mac")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Button("Done") { dismiss() }
            }
            LabeledContent("Status", value: model.connectionStatusLabel)
            if let lastSyncAt = model.lastSyncAt {
                LabeledContent("Last sync") {
                    Text(lastSyncAt, format: .dateTime.month().day().hour().minute())
                }
            }
            if model.connectionState != .connected, !model.isRecovering {
                Button("Reconnect", action: model.retryConnection)
                    .buttonStyle(.borderedProminent)
            }
        }
        .font(.footnote)
        .padding(10)
        .frame(idealWidth: 300)
    }
}

private struct RemoteWorkspacePicker: View {
    private struct Row: Identifiable {
        let workspace: RemoteWorkspaceSummary
        let isAvailable: Bool
        let repositorySummary: String?

        var id: String { workspace.workspaceID }
        var isOpen: Bool { isAvailable && workspace.isOpen }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: RemoteAppModel
    @State private var searchText = ""
    @FocusState private var projectSearchFocused: Bool
    @State private var errorMessage: String?
    let workspaces: [RemoteWorkspaceSummary]
    let selectedWorkspaceID: String?
    let onSelectWorkspace: (String) -> Void

    var body: some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = matchingRows(for: query)
        let openRows = rows.filter(\.isOpen)
        let otherRows = rows.filter { !$0.isOpen }
        return NavigationStack {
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
            .navigationTitle("Projects")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: 0) {
                RemoteSearchField(title: "Search projects", text: $searchText, focus: $projectSearchFocused) {
                    projectSearchFocused = false
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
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
                        Label("No projects", systemImage: "folder").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("No matches").font(.footnote).foregroundStyle(.secondary)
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
        let workspacesByID = Dictionary(
            model.workspaces.map { ($0.workspaceID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let resolvedWorkspaces = workspaces.map { workspacesByID[$0.workspaceID] ?? $0 }
        let nameCounts = resolvedWorkspaces.reduce(into: [String: Int]()) { counts, workspace in
            counts[workspace.name, default: 0] += 1
        }
        return resolvedWorkspaces.compactMap { workspace in
            let matchesName = query.isEmpty || workspace.name.localizedStandardContains(query)
            let matchesRepository = !matchesName && workspace.repositoryRootSummary?.localizedStandardContains(query) == true
            guard matchesName || matchesRepository else { return nil }

            let showsRepository = matchesRepository || nameCounts[workspace.name, default: 0] > 1
            let repositorySummary = showsRepository ? workspace.repositoryRootSummary.flatMap { summary in
                summary.isEmpty || summary == workspace.name ? nil : summary
            } : nil
            return Row(
                workspace: workspace,
                isAvailable: workspacesByID[workspace.workspaceID] != nil,
                repositorySummary: repositorySummary
            )
        }
    }

    private func workspacePickerRow(_ row: Row) -> some View {
        let workspace = row.workspace
        let isSelected = workspace.workspaceID == selectedWorkspaceID
        let workspaceID = UUID(uuidString: workspace.workspaceID)
        let pending = model.pendingWorkspacePresentation.flatMap { $0.workspaceID == workspaceID ? $0 : nil }
        let status = if let pending {
            pending.isOpen ? "Opening on Mac…" : "Closing on Mac…"
        } else if !row.isAvailable {
            "Unavailable"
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
                        if pending != nil || !row.isAvailable {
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
            .disabled(!row.isAvailable)
            .accessibilityLabel(workspace.name)
            .accessibilityValue([row.repositorySummary, status].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            if row.isAvailable, workspace.supportsPresentationControl == true, let workspaceID {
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
                .disabled(!model.canControlChat || model.pendingWorkspacePresentation != nil)
            }
        }
    }
}

private struct MobileSessionDrawerRow: View {
    let row: RemoteSessionNavigationRow
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            RemoteSessionStatusPlate(row: row)
            Text(row.item.title)
                .font(.footnote.weight(isSelected ? .semibold : .medium))
                .lineLimit(1)
            Spacer(minLength: 0)
            RemoteDraftIndicator(item: row.item)
        }
        .padding(.leading, CGFloat(min(row.depth, 5)) * 8)
        .padding(.horizontal, 5)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .background(isSelected ? Color.remoteWarmOrange.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

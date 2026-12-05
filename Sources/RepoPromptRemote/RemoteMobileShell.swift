import SwiftUI
import UIKit
import RepoPromptRemoteProtocol

/// Active phone route: one conversation surface with a project/session drawer and
/// an in-navigation workflow launch state. Authoritative state remains in
/// `RemoteAppModel`; this view owns only navigation presentation.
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

    var body: some View {
        ZStack(alignment: .leading) {
            NavigationStack {
                VStack(spacing: 0) {
                    if let error = model.transientError {
                        RemoteErrorBanner(message: error)
                            .padding(.horizontal, 12)
                    }
                    if showingWorkflowLaunch, let workspace = selectedWorkspace {
                        RemoteWorkflowLaunchView(workspace: workspace, onCancel: closeWorkflowLaunch)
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
                            onShowChats: openDrawer,
                            onRetry: model.retryChatList,
                            onNewSession: openWorkflowLaunch
                        )
                    }
                }
                .navigationTitle(navigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: openDrawer) {
                            Image(systemName: "line.3.horizontal")
                                .font(.body.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Open projects and chats")
                        .accessibilityFocused($drawerFocus, equals: .openButton)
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
                    if !showingWorkflowLaunch {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(action: openWorkflowLaunch) {
                                Image(systemName: "square.and.pencil")
                            }
                            .accessibilityLabel("New session")
                            .disabled(selectedWorkspace == nil)
                        }
                    }
                }
            }
            .accessibilityHidden(drawerIsOpen)
        }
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
            RemoteWorkspacePicker(
                workspaces: choices.workspaces,
                selectedWorkspaceID: selectedWorkspace?.workspaceID,
                onSelectWorkspace: selectWorkspace
            )
            .environmentObject(model)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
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
        .sheet(isPresented: $showingChatDetails) {
            if let session = model.sessions.first(where: { $0.id == selectedSessionID }) {
                RemoteChatDetailsView(session: session, onSelectSession: selectSession(id:))
                    .environmentObject(model)
            }
        }
        .onAppear {
            synchronizeSelection()
            routePendingSessionIfResolvable()
            model.setVisibleSessionID(showingWorkflowLaunch ? nil : selectedSessionID)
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
        .onChange(of: selectedSessionID) { _, sessionID in
            model.setVisibleSessionID(showingWorkflowLaunch ? nil : sessionID)
        }
        .onChange(of: voice.launchRequestedAt) { _, _ in routeVoiceLaunch() }
        .onChange(of: model.connectionState) { _, _ in routeVoiceLaunch() }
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
                        selectedSessionID: selectedSessionID,
                        onShowProjects: showProjects,
                        onSelectChat: selectChat,
                        onNewSession: {
                            closeDrawer()
                            openWorkflowLaunch()
                        },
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
        model.setVisibleSessionID(pendingID)
        closeDrawer()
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
        model.setVisibleSessionID(nil)
    }

    private func selectChat(_ chat: RemoteChatListItem) {
        allowsInitialChatSelection = false
        selectedWorkspaceID = chat.workspaceID
        selectedSessionID = chat.id
        showingWorkflowLaunch = false
        model.setVisibleSessionID(chat.id)
        closeDrawer()
    }

    private func selectSession(id: UUID) {
        guard let chat = chats.first(where: { $0.id == id }) else { return }
        selectChat(chat)
    }

    private func openWorkflowLaunch() {
        guard selectedWorkspace != nil else { return }
        showingWorkflowLaunch = true
        model.setVisibleSessionID(nil)
    }

    private func closeWorkflowLaunch() {
        showingWorkflowLaunch = false
        model.setVisibleSessionID(selectedSessionID)
    }

    /// The session whose details the title opens; nil while launching a workflow or with no chat selected.
    private var detailsSession: SessionRow? {
        guard !showingWorkflowLaunch else { return nil }
        return model.sessions.first(where: { $0.id == selectedSessionID })
    }

    private func openDetails() {
        if detailsSession != nil {
            showingChatDetails = true
        } else {
            showingConnectionDetails = true
        }
    }

    private func openDrawer() { setDrawerOpen(true) }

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
                .font(.headline)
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
    let onShowChats: () -> Void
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
                if hasChats {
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
        guard workspaceName != nil else { return "Pair with your Mac to load projects and chats." }
        if hasChats { return "Choose a chat to continue." }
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
    @EnvironmentObject private var model: RemoteAppModel
    @State private var showingConnectionDetails = false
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

    var body: some View {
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
            .padding(.bottom, 12)

            workspaceMenu

            Divider().padding(.vertical, 16)

            HStack {
                Text("Chats")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(1.2)
                Spacer()
                Button(action: onNewSession) {
                    Image(systemName: "plus")
                        .font(.footnote.weight(.bold))
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("New session")
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 1) {
                    ForEach(rows) { row in
                        Button { onSelectChat(row.item) } label: {
                            MobileSessionDrawerRow(row: row, isSelected: selectedSessionID == row.id)
                        }
                        .buttonStyle(.plain)
                    }

                    historyFooter
                }
            }
            .id(selectedWorkspace?.workspaceID)

            Spacer(minLength: 16)
            connectionFooter
        }
        .padding(.top, 12)
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial)
        .overlay(alignment: .trailing) { Rectangle().fill(.quaternary).frame(width: 1) }
        .shadow(color: .black.opacity(0.18), radius: 24, x: 10, y: 0)
    }

    @ViewBuilder
    private var historyFooter: some View {
        switch historyPhase {
        case .loading?, nil:
            if selectedWorkspace != nil {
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
            if rows.isEmpty {
                Text("No chats in this project yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
    }

    private var workspaceMenu: some View {
        Button(action: onShowProjects) {
            HStack(spacing: 10) {
                WorkspaceMark(isOpen: selectedWorkspace?.isOpen == true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Project").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text(selectedWorkspace?.name ?? "Choose a project")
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

    private var connectionFooter: some View {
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
        }
        .font(.subheadline.weight(.medium))
    }

    private var connectionStatusColor: Color {
        if model.connectionState == .connected { return .green }
        return model.isRecovering ? .yellow : .red
    }
}

struct RemoteConnectionDetailsView: View {
    static let compactHeight: CGFloat = 190

    @EnvironmentObject private var model: RemoteAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.snapshot?.desktop.displayName ?? "Paired Mac")
                    .font(.headline)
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
        .font(.subheadline)
        .padding(20)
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
                    }
                }
                if !otherRows.isEmpty {
                    Section("Other Projects") {
                        ForEach(otherRows, content: workspacePickerRow)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Projects")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search projects"
            )
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay {
                if rows.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView("No Projects", systemImage: "folder")
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(.bar)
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
                            .font(.body)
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
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .lineLimit(1)
        }
        .padding(.leading, CGFloat(min(row.depth, 5)) * 12)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
        .background(isSelected ? Color.remoteWarmOrange.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

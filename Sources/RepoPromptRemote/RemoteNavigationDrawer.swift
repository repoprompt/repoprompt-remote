import RepoPromptRemoteProtocol
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

enum RemoteDrawerFocus: Hashable {
    case openButton
    case closeButton
}

enum RemoteDrawerDrag {
    static let maximumWidth: CGFloat = 350
    static let activationWidth: CGFloat = 72

    static func offset(distance: CGFloat, width: CGFloat) -> CGFloat {
        min(max(distance, 0), width)
    }

    static func openOffset(closeDistance: CGFloat, width: CGFloat) -> CGFloat {
        min(max(width + min(closeDistance, 0), 0), width)
    }

    static func shouldOpen(distance: CGFloat, verticalDistance: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= 12, distance > abs(verticalDistance) else { return false }
        let projectedDistance = distance + velocity * 0.12
        return projectedDistance >= min(width * 0.22, 64)
    }

    static func shouldClose(distance: CGFloat, verticalDistance: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        let leftward = -distance
        guard width > 0,
              leftward >= 48,
              leftward > abs(verticalDistance) * 1.8
        else { return false }
        if leftward >= max(width * 0.40, 128) {
            return true
        }
        return leftward >= 60 && -velocity >= 750
    }
}

/// Observe a pan from the leading part of the content without covering it with a hit target.
struct RemoteDrawerEdgeGesture: UIViewRepresentable {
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

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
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

/// Observe a deliberate leftward pan to close the drawer without interfering
/// with vertical list scrolling, row taps, controls, or text fields.
struct RemoteDrawerCloseGesture: UIViewRepresentable {
    let isEnabled: Bool
    let drawerWidth: CGFloat
    let onDrag: (CGFloat) -> Void
    let onFinish: (Bool) -> Void

    func makeUIView(context: Context) -> CloseGestureView {
        let view = CloseGestureView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: CloseGestureView, context: Context) {
        view.drawerWidth = drawerWidth
        view.onDrag = onDrag
        view.onFinish = onFinish
        view.pan.isEnabled = isEnabled
    }

    static func dismantleUIView(_ view: CloseGestureView, coordinator: ()) {
        view.detach()
    }

    private final class DeliberateLeftPanGestureRecognizer: UIPanGestureRecognizer {
        private var initialPoint: CGPoint = .zero
        private weak var trackedTouch: UITouch?

        override func reset() {
            super.reset()
            initialPoint = .zero
            trackedTouch = nil
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if trackedTouch != nil || touches.count > 1 {
                if state == .possible {
                    state = .failed
                } else {
                    for touch in touches where touch !== trackedTouch {
                        ignore(touch, for: event)
                    }
                }
                return
            }
            guard let touch = touches.first else { return }
            trackedTouch = touch
            initialPoint = touch.location(in: view)
            super.touchesBegan(touches, with: event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let trackedTouch, touches.contains(trackedTouch) else { return }
            if state == .possible {
                let point = trackedTouch.location(in: view)
                let dx = point.x - initialPoint.x
                let dy = point.y - initialPoint.y
                let distance = hypot(dx, dy)
                if distance >= 6, dx >= 0 || abs(dx) <= abs(dy) * 2.2 {
                    state = .failed
                    return
                }
                if dx > -14.5 {
                    return
                }
            }
            super.touchesMoved([trackedTouch], with: event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let trackedTouch else {
                super.touchesEnded(touches, with: event)
                return
            }
            guard touches.contains(trackedTouch) else { return }
            super.touchesEnded([trackedTouch], with: event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let trackedTouch else {
                super.touchesCancelled(touches, with: event)
                return
            }
            guard touches.contains(trackedTouch) else { return }
            super.touchesCancelled([trackedTouch], with: event)
        }
    }

    final class CloseGestureView: UIView, UIGestureRecognizerDelegate {
        var drawerWidth: CGFloat = RemoteDrawerDrag.maximumWidth
        var onDrag: ((CGFloat) -> Void)?
        var onFinish: ((Bool) -> Void)?
        private var beganOffsetX: CGFloat = 0

        lazy var pan: UIPanGestureRecognizer = {
            let recognizer = DeliberateLeftPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            recognizer.maximumNumberOfTouches = 1
            recognizer.delaysTouchesBegan = false
            recognizer.cancelsTouchesInView = true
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
            beganOffsetX = 0
            pan.view?.removeGestureRecognizer(pan)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let point = touch.location(in: self)
            guard bounds.contains(point) else { return false }
            var hitView = touch.view
            while let view = hitView, view !== gestureRecognizer.view {
                if view is UITextField || (view as? UITextView)?.isEditable == true { return false }
                if view is UIControl { return false }
                if let scrollView = view as? UIScrollView, scrollsHorizontally(scrollView) { return false }
                hitView = view.superview
            }
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let translation = pan.translation(in: pan.view)
            return translation.x < -14 && abs(translation.x) > abs(translation.y) * 2.2
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let scrollView = otherGestureRecognizer.view as? UIScrollView else { return false }
            return otherGestureRecognizer === scrollView.panGestureRecognizer && !scrollsHorizontally(scrollView)
        }

        private func scrollsHorizontally(_ scrollView: UIScrollView) -> Bool {
            let inset = scrollView.adjustedContentInset
            return scrollView.isScrollEnabled && (scrollView.alwaysBounceHorizontal
                || scrollView.contentSize.width + inset.left + inset.right > scrollView.bounds.width + 1)
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            let translation = recognizer.translation(in: recognizer.view)
            switch recognizer.state {
            case .began:
                beganOffsetX = translation.x
                onDrag?(0)
            case .changed:
                onDrag?(min(translation.x - beganOffsetX, 0))
            case .ended:
                beganOffsetX = 0
                onFinish?(RemoteDrawerDrag.shouldClose(
                    distance: translation.x,
                    verticalDistance: translation.y,
                    velocity: recognizer.velocity(in: recognizer.view).x,
                    width: drawerWidth
                ))
            case .cancelled, .failed:
                beganOffsetX = 0
                onFinish?(false)
            default:
                break
            }
        }
    }
}

struct RemoteNavigationDrawer: View {
    let drawerIsOpen: Bool
    let selectedWorkspace: RemoteWorkspaceSummary?
    let hasWorkspaces: Bool
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let hasMore: Bool
    let isConnected: Bool
    let projection: RemoteSessionNavigationProjectionResult
    let selectedSessionID: UUID?
    @Binding var sortOrder: RemoteSessionSortOrder
    @Binding var filter: RemoteSessionFilter
    @Binding var search: String
    let registerSearchShortcut: Bool
    let onShowProjects: () -> Void
    let onSelectChat: (RemoteChatListItem) -> Void
    let onToggleExpand: (RemoteSessionNavigationRow) -> Void
    let onExpandAll: () -> Void
    let onCollapseAll: () -> Void
    let onNewSession: () -> Void
    let onRetryHistory: () -> Void
    let onLoadMore: () -> Void
    let onConnectionDetails: () -> Void
    let onSettings: () -> Void
    let onClose: () -> Void
    let drawerFocus: AccessibilityFocusState<RemoteDrawerFocus?>.Binding

    @FocusState private var searchFocused: Bool

    private func select(_ item: RemoteChatListItem) {
        searchFocused = false
        search = ""
        onSelectChat(item)
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsSections = sortOrder.showsSectionHeaders && query.isEmpty
        let singleMatchItem: RemoteChatListItem? = if !query.isEmpty, projection.directSearchMatchIDs.count == 1,
            let matchID = projection.directSearchMatchIDs.first
        {
            projection.rows.first(where: { $0.id == matchID })?.item
        } else {
            nil
        }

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
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close navigation")
                .accessibilityFocused(drawerFocus, equals: .closeButton)
            }
            .padding(.horizontal, 4)

            if !searchFocused {
                RemoteWorkspaceButton(
                    workspace: selectedWorkspace,
                    isDisabled: !hasWorkspaces,
                    action: onShowProjects
                )
            }

            HStack(spacing: 6) {
                RemoteSearchField(
                    title: "Search chats",
                    text: $search,
                    focus: $searchFocused,
                    singleMatch: singleMatchItem != nil,
                    registerKeyboardShortcut: registerSearchShortcut
                ) {
                    searchFocused = false
                    if let singleMatchItem {
                        select(singleMatchItem)
                    }
                }

                Button(action: onNewSession) {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New session")
                .disabled(selectedWorkspace == nil)
            }
            .padding(.bottom, 4)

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
            .padding(.bottom, 4)

            List {
                if query.isEmpty, let workspace = selectedWorkspace {
                    RemoteNewChatDraftButton(workspaceID: workspace.workspaceID, action: onNewSession)
                        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }

                if showsSections {
                    ForEach(projection.sections) { group in
                        Section {
                            ForEach(group.rows) { row in
                                RemoteSessionRowContent(
                                    row: row,
                                    isSelected: selectedSessionID == row.id,
                                    showsSelectionBackground: true,
                                    onSelect: { select(row.item) },
                                    onToggleExpand: { onToggleExpand(row) }
                                )
                                .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        } header: {
                            RemoteSessionSectionHeader(
                                section: group.section,
                                count: group.rootCount,
                                usesMaterialBackground: true
                            )
                            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                        }
                        .listSectionSeparator(.hidden)
                    }
                } else {
                    ForEach(projection.rows) { row in
                        RemoteSessionRowContent(
                            row: row,
                            isSelected: selectedSessionID == row.id,
                            showsSelectionBackground: true,
                            onSelect: { select(row.item) },
                            onToggleExpand: { onToggleExpand(row) }
                        )
                        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }

                if projection.rows.isEmpty {
                    RemoteSessionFilteredEmptyState(
                        query: query,
                        filter: $filter,
                        totalTreeCount: projection.totalTreeCount
                    )
                    .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                if query.isEmpty || hasMore || historyPhase == .loading || historyPhase == .failed {
                    RemoteHistoryFooter(
                        phase: historyPhase,
                        hasWorkspace: selectedWorkspace != nil,
                        isEmpty: projection.totalTreeCount == 0,
                        isConnected: isConnected,
                        hasMore: hasMore,
                        onRetry: onRetryHistory,
                        onLoadMore: onLoadMore
                    )
                    .listRowInsets(EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .remoteCompactList()
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .id(selectedWorkspace?.workspaceID)
            .onChange(of: selectedWorkspace?.workspaceID) { _, _ in search = "" }
            .onChange(of: drawerIsOpen) { _, open in
                if !open { searchFocused = false }
            }

            if !searchFocused {
                RemoteNavigationFooter(
                    onConnectionDetails: onConnectionDetails,
                    onSettings: onSettings
                )
            }
        }
        .padding(.top, 4)
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial)
        .contentShape(Rectangle())
        .shadow(color: .black.opacity(0.18), radius: 24, x: 10, y: 0)
    }
}

struct RemoteNavigationDrawerOverlay: View {
    let drawerIsOpen: Bool
    let allowsCloseGesture: Bool
    let drawerDragDistance: CGFloat?
    let drawerCloseDragDistance: CGFloat
    let selectedWorkspace: RemoteWorkspaceSummary?
    let hasWorkspaces: Bool
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let hasMore: Bool
    let isConnected: Bool
    let projection: RemoteSessionNavigationProjectionResult
    let selectedSessionID: UUID?
    @Binding var sortOrder: RemoteSessionSortOrder
    @Binding var filter: RemoteSessionFilter
    @Binding var search: String
    let registerSearchShortcut: Bool
    let onShowProjects: () -> Void
    let onSelectChat: (RemoteChatListItem) -> Void
    let onToggleExpand: (RemoteSessionNavigationRow) -> Void
    let onExpandAll: () -> Void
    let onCollapseAll: () -> Void
    let onNewSession: () -> Void
    let onRetryHistory: () -> Void
    let onLoadMore: () -> Void
    let onConnectionDetails: () -> Void
    let onSettings: () -> Void
    let onClose: () -> Void
    let onCloseDragChanged: (CGFloat) -> Void
    let onCloseDragEnded: (Bool) -> Void
    let drawerFocus: AccessibilityFocusState<RemoteDrawerFocus?>.Binding

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, RemoteDrawerDrag.maximumWidth)
            let offset: CGFloat = if drawerIsOpen {
                RemoteDrawerDrag.openOffset(closeDistance: drawerCloseDragDistance, width: width)
            } else {
                RemoteDrawerDrag.offset(distance: drawerDragDistance ?? 0, width: width)
            }
            let exposedScrimWidth = max(geometry.size.width - offset, 0)

            ZStack {
                if width > 0, drawerIsOpen || drawerDragDistance != nil {
                    Color.black.opacity(0.28 * (offset / width))
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.opacity)

                    if drawerIsOpen, exposedScrimWidth > 0 {
                        Color.clear
                            .frame(width: exposedScrimWidth, height: geometry.size.height)
                            .contentShape(Rectangle())
                            .onTapGesture(perform: onClose)
                            .position(x: offset + exposedScrimWidth / 2, y: geometry.size.height / 2)
                            .accessibilityLabel("Close navigation")
                            .accessibilityAddTraits(.isButton)
                    }

                    RemoteNavigationDrawer(
                        drawerIsOpen: drawerIsOpen,
                        selectedWorkspace: selectedWorkspace,
                        hasWorkspaces: hasWorkspaces,
                        historyPhase: historyPhase,
                        hasMore: hasMore,
                        isConnected: isConnected,
                        projection: projection,
                        selectedSessionID: selectedSessionID,
                        sortOrder: $sortOrder,
                        filter: $filter,
                        search: $search,
                        registerSearchShortcut: registerSearchShortcut,
                        onShowProjects: onShowProjects,
                        onSelectChat: onSelectChat,
                        onToggleExpand: onToggleExpand,
                        onExpandAll: onExpandAll,
                        onCollapseAll: onCollapseAll,
                        onNewSession: onNewSession,
                        onRetryHistory: onRetryHistory,
                        onLoadMore: onLoadMore,
                        onConnectionDetails: onConnectionDetails,
                        onSettings: onSettings,
                        onClose: onClose,
                        drawerFocus: drawerFocus
                    )
                    .frame(width: width)
                    .position(x: offset - width / 2, y: geometry.size.height / 2)
                    .transition(.offset(x: -offset))
                    .accessibilityHidden(!drawerIsOpen)
                    .accessibilityAction(.escape, onClose)
                }
            }
            .background {
                RemoteDrawerCloseGesture(
                    isEnabled: drawerIsOpen && allowsCloseGesture && width > 0,
                    drawerWidth: width,
                    onDrag: onCloseDragChanged,
                    onFinish: onCloseDragEnded
                )
            }
        }
        .allowsHitTesting(drawerIsOpen)
    }
}

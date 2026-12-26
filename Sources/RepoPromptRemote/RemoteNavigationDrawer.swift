import RepoPromptRemoteProtocol
import SwiftUI
import UIKit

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
        guard width > 0, leftward >= 12, leftward > abs(verticalDistance) else { return false }
        let projectedDistance = leftward + (-velocity) * 0.12
        return projectedDistance >= min(width * 0.22, 64)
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

struct RemoteNavigationDrawer: View {
    let selectedWorkspace: RemoteWorkspaceSummary?
    let hasWorkspaces: Bool
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let hasMore: Bool
    let isConnected: Bool
    let rows: [RemoteSessionNavigationRow]
    let selectedSessionID: UUID?
    let registerSearchShortcut: Bool
    let onShowProjects: () -> Void
    let onSelectChat: (RemoteChatListItem) -> Void
    let onNewSession: () -> Void
    let onRetryHistory: () -> Void
    let onLoadMore: () -> Void
    let onConnectionDetails: () -> Void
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
                    singleMatch: !query.isEmpty && matches.count == 1,
                    registerKeyboardShortcut: registerSearchShortcut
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
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New session")
                .disabled(selectedWorkspace == nil)
            }
            .padding(.bottom, 2)

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 2) {
                    if query.isEmpty, let workspace = selectedWorkspace {
                        RemoteNewChatDraftButton(workspaceID: workspace.workspaceID, action: onNewSession)
                            .padding(.horizontal, 5)
                    }
                    ForEach(matches) { row in
                        Button {
                            searchFocused = false
                            onSelectChat(row.item)
                        } label: {
                            RemoteSessionRowContent(
                                row: row,
                                isSelected: selectedSessionID == row.id,
                                showsSelectionBackground: true
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if matches.isEmpty, !query.isEmpty {
                        Text("No matches")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    }
                    if query.isEmpty || hasMore || historyPhase == .loading || historyPhase == .failed {
                        RemoteHistoryFooter(
                            phase: historyPhase,
                            hasWorkspace: selectedWorkspace != nil,
                            isEmpty: rows.isEmpty,
                            isConnected: isConnected,
                            hasMore: hasMore,
                            onRetry: onRetryHistory,
                            onLoadMore: onLoadMore
                        )
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .id(selectedWorkspace?.workspaceID)
            .onChange(of: selectedWorkspace?.workspaceID) { _, _ in search = "" }

            if !searchFocused {
                Spacer(minLength: 0)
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
        .shadow(color: .black.opacity(0.18), radius: 24, x: 10, y: 0)
    }
}

struct RemoteNavigationDrawerOverlay: View {
    let drawerIsOpen: Bool
    let drawerDragDistance: CGFloat?
    let drawerCloseDragDistance: CGFloat
    let selectedWorkspace: RemoteWorkspaceSummary?
    let hasWorkspaces: Bool
    let historyPhase: RemoteWorkspaceHistory.Phase?
    let hasMore: Bool
    let isConnected: Bool
    let rows: [RemoteSessionNavigationRow]
    let selectedSessionID: UUID?
    let registerSearchShortcut: Bool
    let onShowProjects: () -> Void
    let onSelectChat: (RemoteChatListItem) -> Void
    let onNewSession: () -> Void
    let onRetryHistory: () -> Void
    let onLoadMore: () -> Void
    let onConnectionDetails: () -> Void
    let onSettings: () -> Void
    let onClose: () -> Void
    let onCloseDragChanged: (CGFloat) -> Void
    let onCloseDragEnded: (Bool) -> Void
    let drawerFocus: AccessibilityFocusState<RemoteDrawerFocus?>.Binding

    @State private var isTrackingCloseDrag = false

    var body: some View {
        GeometryReader { geometry in
            let width = min(geometry.size.width, RemoteDrawerDrag.maximumWidth)
            let offset: CGFloat = if drawerIsOpen {
                RemoteDrawerDrag.openOffset(closeDistance: drawerCloseDragDistance, width: width)
            } else {
                RemoteDrawerDrag.offset(distance: drawerDragDistance ?? 0, width: width)
            }

            ZStack {
                if width > 0, drawerIsOpen || drawerDragDistance != nil {
                    Color.black.opacity(0.28 * (offset / width))
                        .ignoresSafeArea()
                        .accessibilityHidden(true)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onClose)
                        .transition(.opacity)

                    RemoteNavigationDrawer(
                        selectedWorkspace: selectedWorkspace,
                        hasWorkspaces: hasWorkspaces,
                        historyPhase: historyPhase,
                        hasMore: hasMore,
                        isConnected: isConnected,
                        rows: rows,
                        selectedSessionID: selectedSessionID,
                        registerSearchShortcut: registerSearchShortcut,
                        onShowProjects: onShowProjects,
                        onSelectChat: onSelectChat,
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
            .simultaneousGesture(
                DragGesture(minimumDistance: 12, coordinateSpace: .global)
                    .onChanged { value in
                        guard drawerIsOpen else { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if isTrackingCloseDrag || (dx < -10 && abs(dx) > abs(dy)) {
                            isTrackingCloseDrag = true
                            onCloseDragChanged(min(dx, 0))
                        }
                    }
                    .onEnded { value in
                        guard isTrackingCloseDrag else { return }
                        isTrackingCloseDrag = false
                        let shouldClose = RemoteDrawerDrag.shouldClose(
                            distance: value.translation.width,
                            verticalDistance: value.translation.height,
                            velocity: value.velocity.width,
                            width: width
                        )
                        onCloseDragEnded(shouldClose)
                    }
            )
            .onChange(of: drawerIsOpen) { _, open in
                if !open { isTrackingCloseDrag = false }
            }
        }
        .allowsHitTesting(drawerIsOpen)
    }
}

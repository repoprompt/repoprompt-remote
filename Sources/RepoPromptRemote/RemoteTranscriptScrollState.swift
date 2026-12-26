import Foundation
import RepoPromptRemoteProtocol
import SwiftUI

enum RemoteConversationLayout {
    static let maxWidth: CGFloat = 840
}

let remoteTranscriptBubbleRadius: CGFloat = 15

enum RemoteTranscriptViewportUpdate: Equatable {
    case initial
    case preserve
    case tailUpdated
    case newActivity

    static func classify(
        oldItems: [RemoteTranscriptItem],
        newItems: [RemoteTranscriptItem]
    ) -> Self {
        guard !oldItems.isEmpty else { return .initial }
        guard let oldTail = oldItems.last,
              let tailIndex = newItems.firstIndex(where: { $0.id == oldTail.id })
        else { return .preserve }

        let oldIDs = Set(oldItems.map(\.id))
        let hasAppendedItem = newItems.index(after: tailIndex) < newItems.endIndex
            && newItems[newItems.index(after: tailIndex)...].contains { !oldIDs.contains($0.id) }
        let updatedTail = newItems[tailIndex]
        if hasAppendedItem || hasNewContent(in: updatedTail, after: oldTail) {
            return .newActivity
        }
        return sameActivityContent(oldTail, updatedTail) ? .preserve : .tailUpdated
    }

    private static func hasNewContent(in item: RemoteTranscriptItem, after previous: RemoteTranscriptItem) -> Bool {
        if let text = item.text, !text.isEmpty, text != previous.text { return true }
        let previousAttachments = Set(previous.attachments?.map(\.id) ?? [])
        return item.attachments?.contains { !previousAttachments.contains($0.id) } == true
    }

    private static func sameActivityContent(
        _ lhs: RemoteTranscriptItem,
        _ rhs: RemoteTranscriptItem
    ) -> Bool {
        lhs.turnID == rhs.turnID
            && lhs.timestamp == rhs.timestamp
            && lhs.sequenceIndex == rhs.sequenceIndex
            && lhs.kind == rhs.kind
            && lhs.semanticKind == rhs.semanticKind
            && lhs.role == rhs.role
            && lhs.text == rhs.text
            && lhs.toolName == rhs.toolName
            && lhs.toolStatus == rhs.toolStatus
            && lhs.summaryOnly == rhs.summaryOnly
            && lhs.attachments?.map(\.id) == rhs.attachments?.map(\.id)
    }
}

struct RemoteTranscriptFollowState: Equatable {
    static let bottomTolerance: CGFloat = 60

    private(set) var followsLatest = true
    private(set) var showsNewActivity = false

    mutating func updatePosition(isNearBottom: Bool, duringUserScroll: Bool) {
        if isNearBottom {
            resumeFollowing()
        } else if duringUserScroll {
            followsLatest = false
        }
    }

    /// Returns whether an update should advance the viewport.
    mutating func receive(_ update: RemoteTranscriptViewportUpdate) -> Bool {
        guard update == .newActivity || update == .tailUpdated else { return false }
        if followsLatest { return true }
        if update == .newActivity { showsNewActivity = true }
        return false
    }

    mutating func resumeFollowing() {
        followsLatest = true
        showsNewActivity = false
    }

    mutating func pauseFollowing() {
        followsLatest = false
    }
}

struct RemoteTranscriptQuickScrollState: Equatable {
    static let autoHideDelay: Duration = .milliseconds(1800)

    var isScrollable = false
    var isNearTop = true
    var isNearBottom = true
    var hasMoreOlder = false
    var showsNewActivity = false
    var isUserScrolling = false
    var isTemporarilyVisible = false
    var isJumpingToTop = false

    var showsTopButton: Bool {
        ((isScrollable && !isNearTop) || hasMoreOlder) && (isTemporarilyVisible || isJumpingToTop)
    }

    var showsBottomButton: Bool {
        (isScrollable && !isNearBottom && isTemporarilyVisible) || showsNewActivity
    }

    var isVisible: Bool {
        showsTopButton || showsBottomButton
    }

    /// True when only new streaming activity needs attention while the user is idle.
    var showsCompactNewActivityPill: Bool {
        showsNewActivity && !showsTopButton && !isTemporarilyVisible
    }

    private var canRevealQuickScroll: Bool {
        isScrollable || hasMoreOlder
    }

    mutating func updateScrollGeometry(
        isScrollable: Bool,
        isNearTop: Bool,
        isNearBottom: Bool,
        hasMoreOlder: Bool
    ) {
        self.isScrollable = isScrollable
        self.isNearTop = isNearTop
        self.isNearBottom = isNearBottom
        self.hasMoreOlder = hasMoreOlder
    }

    mutating func setUserScrolling(_ scrolling: Bool) {
        isUserScrolling = scrolling
        if scrolling, canRevealQuickScroll {
            isTemporarilyVisible = true
        }
    }

    mutating func revealTemporarily() {
        guard canRevealQuickScroll else { return }
        isTemporarilyVisible = true
    }

    mutating func hideAfterInactivity() {
        guard !isUserScrolling else { return }
        isTemporarilyVisible = false
    }

    mutating func beginJumpToTop() {
        isJumpingToTop = true
        if canRevealQuickScroll {
            isTemporarilyVisible = true
        }
    }

    mutating func cancelJumpToTop() {
        isJumpingToTop = false
    }

    mutating func handleJumpToBottom() {
        isJumpingToTop = false
        showsNewActivity = false
        isNearBottom = true
        isTemporarilyVisible = false
    }

    mutating func reset() {
        self = Self()
    }
}

enum RemoteTranscriptAutoPrefetchTrigger: Equatable {
    case warmInitial(followsLatest: Bool, didWarmPrefetch: Bool)
    case scrollMetrics(
        distanceFromTop: CGFloat,
        viewportHeight: CGFloat,
        isScrollingUp: Bool,
        followsLatest: Bool = false
    )
    case fallbackTopAppear(elementIndex: Int)
}

enum RemoteTranscriptAutoPrefetchPolicy {
    static let minLookaheadDistance: CGFloat = 1200
    static let lookaheadViewportMultiplier: CGFloat = 2.0
    static let upwardLookaheadMultiplier: CGFloat = 1.5
    static let fallbackTopAppearThreshold = 8

    static func lookaheadDistance(viewportHeight: CGFloat) -> CGFloat {
        max(viewportHeight * lookaheadViewportMultiplier, minLookaheadDistance)
    }

    static func upwardLookaheadDistance(viewportHeight: CGFloat) -> CGFloat {
        lookaheadDistance(viewportHeight: viewportHeight) * upwardLookaheadMultiplier
    }

    static func shouldResetRetryGate(
        distanceFromTop: CGFloat,
        viewportHeight: CGFloat,
        isScrollingUp: Bool
    ) -> Bool {
        !isScrollingUp && distanceFromTop > upwardLookaheadDistance(viewportHeight: viewportHeight)
    }

    static func shouldPrefetch(
        trigger: RemoteTranscriptAutoPrefetchTrigger,
        didInitialScroll: Bool,
        isConnected: Bool,
        hasMore: Bool,
        olderPageState: RemoteTranscriptLoadState,
        allowRetryAfterFailure: Bool = false
    ) -> Bool {
        guard didInitialScroll, isConnected, hasMore else { return false }

        switch olderPageState {
        case .idle:
            break
        case .loading:
            return false
        case .failed:
            guard allowRetryAfterFailure else { return false }
        }

        switch trigger {
        case let .warmInitial(followsLatest, didWarmPrefetch):
            return followsLatest && !didWarmPrefetch
        case let .scrollMetrics(distanceFromTop, viewportHeight, isScrollingUp, followsLatest):
            if isScrollingUp {
                return distanceFromTop <= upwardLookaheadDistance(viewportHeight: viewportHeight)
            }
            guard !followsLatest else { return false }
            return distanceFromTop <= lookaheadDistance(viewportHeight: viewportHeight)
        case let .fallbackTopAppear(elementIndex):
            return elementIndex >= 0 && elementIndex < fallbackTopAppearThreshold
        }
    }

    static func compensatedPrependY(
        contentOffsetY: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        viewportHeight: CGFloat,
        oldContentHeight: CGFloat,
        newContentHeight: CGFloat
    ) -> CGFloat {
        let delta = max(0, newContentHeight - oldContentHeight)
        let rawY = contentOffsetY + topInset + delta
        let maxY = max(0, newContentHeight + topInset + bottomInset - viewportHeight)
        return min(max(0, rawY), maxY)
    }
}

/// Non-observable reference storage for high-frequency scroll metrics and visibility
/// tracking so 60/120 Hz scrolling never triggers SwiftUI body invalidations.
@MainActor
final class RemoteTranscriptScrollStorage {
    var visibleItemIDs: Set<UUID> = []
    var transcriptBottom: CGFloat?
    var viewportBottom: CGFloat = 0
    var isUserScrolling = false
    var isUserInteracting = false
    var wantsFollowAfterScroll = false
    var didWarmPrefetchForSession = false
    var requireLeavingTopBeforeAutoRetry = false
    var lastDistanceFromTop: CGFloat?
    var lastViewportHeight: CGFloat?
    var scrollToEdge18: ((Edge, Bool, Double) -> Void)?
    var scrollToY18: ((CGFloat) -> Void)?

    private var pendingPrependCompensationDeadline: ContinuousClock.Instant?
    private var prependCompensationHasStarted = false
    private var deferredPrependHeightDelta: CGFloat = 0
    private var pendingBottomPinDeadline: ContinuousClock.Instant?
    private var pendingTopPinDeadline: ContinuousClock.Instant?
    private var programmaticBottomScrollDeadline: ContinuousClock.Instant?
    private var followScrollScheduled = false
    private var quickScrollHideTask: Task<Void, Never>?
    private var jumpToTopTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0

    nonisolated static func isOlderPagePrepend(
        oldItems: [RemoteTranscriptItem],
        newItems: [RemoteTranscriptItem]
    ) -> Bool {
        guard let oldFirst = oldItems.first,
              let newFirst = newItems.first,
              newItems.count > oldItems.count,
              oldFirst.id != newFirst.id
        else { return false }
        return newItems.contains { $0.id == oldFirst.id }
    }

    func reset() {
        sessionGeneration &+= 1
        visibleItemIDs.removeAll(keepingCapacity: true)
        transcriptBottom = nil
        isUserScrolling = false
        isUserInteracting = false
        wantsFollowAfterScroll = false
        didWarmPrefetchForSession = false
        requireLeavingTopBeforeAutoRetry = false
        lastDistanceFromTop = nil
        lastViewportHeight = nil
        clearPendingPrependStates()
        clearProgrammaticBottomScroll()
        followScrollScheduled = false
        cancelQuickScrollAutoHide()
        cancelJumpToTop()
    }

    func armPrependCompensation() {
        pendingPrependCompensationDeadline = ContinuousClock.now + .milliseconds(600)
        prependCompensationHasStarted = false
        deferredPrependHeightDelta = 0
        pendingBottomPinDeadline = nil
        pendingTopPinDeadline = nil
    }

    /// Returns true while inside the prepend compensation window.
    /// On the first geometry change, tightens the window to ~250ms so multi-pass
    /// `LazyVStack` refinements can settle cleanly without leaking into later changes.
    func consumePrependCompensationPass() -> Bool {
        guard let deadline = pendingPrependCompensationDeadline else { return false }
        let now = ContinuousClock.now
        guard now <= deadline else {
            pendingPrependCompensationDeadline = nil
            prependCompensationHasStarted = false
            return false
        }
        if !prependCompensationHasStarted {
            prependCompensationHasStarted = true
            pendingPrependCompensationDeadline = min(deadline, now + .milliseconds(250))
        }
        return true
    }

    func deferPrependCompensation(heightDelta: CGFloat) {
        guard heightDelta > 0 else { return }
        deferredPrependHeightDelta += heightDelta
    }

    func consumeDeferredPrependCompensationDelta() -> CGFloat {
        let delta = deferredPrependHeightDelta
        deferredPrependHeightDelta = 0
        pendingPrependCompensationDeadline = nil
        prependCompensationHasStarted = false
        return delta
    }

    func armBottomPinAfterPrepend() {
        pendingBottomPinDeadline = ContinuousClock.now + .milliseconds(600)
        pendingPrependCompensationDeadline = nil
        prependCompensationHasStarted = false
        deferredPrependHeightDelta = 0
        pendingTopPinDeadline = nil
    }

    func consumeBottomPinAfterPrepend() -> Bool {
        guard let deadline = pendingBottomPinDeadline else { return false }
        pendingBottomPinDeadline = nil
        return ContinuousClock.now <= deadline
    }

    func armTopPinAfterPrepend() {
        pendingTopPinDeadline = ContinuousClock.now + .milliseconds(600)
        pendingPrependCompensationDeadline = nil
        prependCompensationHasStarted = false
        deferredPrependHeightDelta = 0
        pendingBottomPinDeadline = nil
    }

    var isTopPinAfterPrependArmed: Bool {
        guard let deadline = pendingTopPinDeadline else { return false }
        if ContinuousClock.now <= deadline {
            return true
        }
        pendingTopPinDeadline = nil
        return false
    }

    func consumeTopPinAfterPrepend() -> Bool {
        guard let deadline = pendingTopPinDeadline else { return false }
        pendingTopPinDeadline = nil
        return ContinuousClock.now <= deadline
    }

    func clearPendingPrependStates() {
        pendingPrependCompensationDeadline = nil
        prependCompensationHasStarted = false
        deferredPrependHeightDelta = 0
        pendingBottomPinDeadline = nil
        pendingTopPinDeadline = nil
    }

    func beginProgrammaticBottomScroll(duration: Duration = .milliseconds(320)) {
        programmaticBottomScrollDeadline = ContinuousClock.now + duration
    }

    var isProgrammaticBottomScrollInFlight: Bool {
        guard let deadline = programmaticBottomScrollDeadline else { return false }
        if ContinuousClock.now <= deadline {
            return true
        }
        programmaticBottomScrollDeadline = nil
        return false
    }

    func clearProgrammaticBottomScroll() {
        programmaticBottomScrollDeadline = nil
    }

    func scheduleQuickScrollAutoHide(
        delay: Duration = RemoteTranscriptQuickScrollState.autoHideDelay,
        onHide: @escaping @MainActor () -> Void
    ) {
        quickScrollHideTask?.cancel()
        let generation = sessionGeneration
        quickScrollHideTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
            self.quickScrollHideTask = nil
            onHide()
        }
    }

    func cancelQuickScrollAutoHide() {
        quickScrollHideTask?.cancel()
        quickScrollHideTask = nil
    }

    func startJumpToTop(_ operation: @escaping @MainActor () async -> Void) {
        jumpToTopTask?.cancel()
        let generation = sessionGeneration
        jumpToTopTask = Task { @MainActor [weak self] in
            await operation()
            guard let self, self.sessionGeneration == generation else { return }
            self.jumpToTopTask = nil
        }
    }

    func cancelJumpToTop() {
        jumpToTopTask?.cancel()
        jumpToTopTask = nil
    }

    func scheduleFollowScroll(
        reduceMotion: Bool,
        shouldFollow: @escaping @MainActor () -> Bool,
        perform: @escaping @MainActor (_ animated: Bool) -> Void
    ) {
        guard !followScrollScheduled else { return }
        followScrollScheduled = true
        let generation = sessionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            self.followScrollScheduled = false
            guard shouldFollow() else { return }
            perform(!reduceMotion)
        }
    }
}

struct RemoteTranscriptBottomPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat?

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue()
    }
}

struct RemoteTranscriptViewportBottomPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct RemoteTranscriptScrollMetrics: Equatable {
    static let topTolerance: CGFloat = 80
    static let scrollableHeightMultiplier: CGFloat = 1.15

    let contentOffsetY: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let visibleViewportHeight: CGFloat
    let distanceFromTop: CGFloat
    let distanceFromBottom: CGFloat
    let isNearTop: Bool
    let isNearBottom: Bool
    let isScrollable: Bool

    static func visibleViewportHeight(
        viewportHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> CGFloat {
        max(1, viewportHeight - topInset - bottomInset)
    }

    static func isContentScrollable(
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> Bool {
        let visibleHeight = visibleViewportHeight(
            viewportHeight: viewportHeight,
            topInset: topInset,
            bottomInset: bottomInset
        )
        return contentHeight > visibleHeight * scrollableHeightMultiplier
    }

    init(
        contentOffsetY: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        visibleRectMaxY: CGFloat? = nil
    ) {
        self.contentOffsetY = contentOffsetY
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.contentHeight = contentHeight
        self.viewportHeight = viewportHeight
        let resolvedVisibleHeight = Self.visibleViewportHeight(
            viewportHeight: viewportHeight,
            topInset: topInset,
            bottomInset: bottomInset
        )
        visibleViewportHeight = resolvedVisibleHeight
        distanceFromTop = max(0, contentOffsetY + topInset)
        // The visible rect spans the full scroll view, including the composer inset.
        let resolvedMaxY = visibleRectMaxY ?? (contentOffsetY + viewportHeight)
        distanceFromBottom = max(0, contentHeight + bottomInset - resolvedMaxY)
        isNearTop = distanceFromTop <= Self.topTolerance
        isNearBottom = distanceFromBottom <= RemoteTranscriptFollowState.bottomTolerance
        isScrollable = contentHeight > resolvedVisibleHeight * Self.scrollableHeightMultiplier
    }
}

@available(iOS 18.0, *)
extension RemoteTranscriptScrollMetrics {
    init(_ geometry: ScrollGeometry) {
        self.init(
            contentOffsetY: geometry.visibleRect.minY,
            topInset: geometry.contentInsets.top,
            bottomInset: geometry.contentInsets.bottom,
            contentHeight: geometry.contentSize.height,
            viewportHeight: geometry.containerSize.height,
            visibleRectMaxY: geometry.visibleRect.maxY
        )
    }
}

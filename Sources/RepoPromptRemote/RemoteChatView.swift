import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteChatView: View {
    private static let transcriptBottomSpacing = RemoteChatComposer.transcriptFadeHeight + 3

    @EnvironmentObject private var model: RemoteAppModel
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteTranscriptStore.self) private var transcriptStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @Environment(RemoteComposerDraftStore.self) private var composerDrafts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let sessionID: UUID
    let workspaceID: String
    let title: String
    let initialRunState: RemoteRunState?

    @State private var expandedGroupIDs: Set<String> = []
    @State private var expandedDetailIDs: Set<UUID> = []
    @State private var didInitialScroll = false
    @State private var follow = RemoteTranscriptFollowState()
    @State private var quickScroll = RemoteTranscriptQuickScrollState()
    @State private var scrollStorage = RemoteTranscriptScrollStorage()
    @GestureState private var isTrackingDrag = false
    @State private var prependAnchorID: UUID?

    init(
        sessionID: UUID,
        workspaceID: String,
        title: String,
        initialRunState: RemoteRunState?
    ) {
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.title = title
        self.initialRunState = initialRunState
    }

    private var session: SessionRow? {
        sessionStore.session(id: sessionID)
    }

    private var items: [RemoteTranscriptItem] {
        transcriptStore.transcriptItems(for: sessionID)
    }

    private var presentation: [RemoteTranscriptPresentationElement] {
        transcriptStore.presentationElements(for: sessionID)
    }

    private var timeline: RemoteTranscriptTimelineState? {
        transcriptStore.timeline(for: sessionID)
    }

    private var runState: RemoteRunState {
        session?.runState ?? initialRunState ?? .idle
    }

    private var runNoticeState: RemoteRunState? {
        guard session?.pendingInteraction == nil else { return nil }
        switch runState {
        case .opening, .working, .waitingForInput, .blocked, .cancelled:
            return runState
        case .failed:
            let latestTurn = items.last?.turnID
            return items.reversed().prefix { $0.turnID == latestTurn }
                .contains { $0.role == "error" } ? nil : .failed
        case .completed, .idle:
            return nil
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            transcriptScrollView(proxy: proxy)
            .overlay(alignment: .top) {
                olderPageLoadingOverlay
            }
            .overlay(alignment: .bottomTrailing) {
                quickScrollOverlay(proxy: proxy)
                    .padding(.trailing, 10)
                    .padding(.bottom, 8)
                    .frame(maxWidth: RemoteConversationLayout.maxWidth, alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .allowsHitTesting(quickScroll.isVisible)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: items) { oldItems, newItems in
                handleItemsChanged(oldItems: oldItems, newItems: newItems, proxy: proxy)
            }
            .onChange(of: timeline?.initialLoadState) { oldState, newState in
                if oldState == .loading, newState == .idle {
                    maybeTriggerWarmPrefetch()
                }
            }
            .onChange(of: timeline?.hasOlder ?? false) { _, hasMore in
                if quickScroll.hasMoreOlder != hasMore {
                    quickScroll.hasMoreOlder = hasMore
                }
                if hasMore {
                    maybeTriggerWarmPrefetch()
                }
            }
            .onChange(of: timeline?.olderPageState) { _, newState in
                if case .failed = newState {
                    prependAnchorID = nil
                    scrollStorage.clearPendingPrependStates()
                    scrollStorage.requireLeavingTopBeforeAutoRetry = true
                } else if newState != .loading {
                    prependAnchorID = nil
                }
            }
            .onChange(of: follow.showsNewActivity) { _, showsNewActivity in
                if quickScroll.showsNewActivity != showsNewActivity {
                    quickScroll.showsNewActivity = showsNewActivity
                }
            }
            .onChange(of: connectionSupervisor.connectionState) { _, state in
                if state != .connected {
                    prependAnchorID = nil
                    scrollStorage.clearPendingPrependStates()
                    cancelJumpToTop()
                } else {
                    maybeTriggerWarmPrefetch()
                }
            }
            .onChange(of: runNoticeState) { _, _ in
                followLatest(using: proxy)
            }
            .onChange(of: session?.pendingInteraction?.id) { _, interactionID in
                if interactionID != nil {
                    if follow.receive(.newActivity) { followLatest(using: proxy) }
                } else {
                    followLatest(using: proxy)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: Self.transcriptBottomSpacing)

                    RemoteChatComposer(
                        draft: composerDrafts.draft(workspaceID: workspaceID, sessionID: sessionID),
                        runState: runState
                    )
                }
                .background {
                    if #unavailable(iOS 18.0) {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: RemoteTranscriptViewportBottomPreferenceKey.self,
                                value: geometry.frame(in: .named("transcript-scroll-space")).minY
                            )
                        }
                    }
                }
            }
            .coordinateSpace(name: "transcript-scroll-space")
            .onPreferenceChange(RemoteTranscriptViewportBottomPreferenceKey.self) { bottom in
                guard bottom > 0, abs(scrollStorage.viewportBottom - bottom) > 0.5 else { return }
                scrollStorage.viewportBottom = bottom
                followLatest(using: proxy)
            }
            .task(id: sessionID) {
                didInitialScroll = false
                follow.resumeFollowing()
                quickScroll.reset()
                prependAnchorID = nil
                scrollStorage.reset()
                if !items.isEmpty {
                    didInitialScroll = true
                    quickScroll.hasMoreOlder = transcriptStore.transcriptHasMore(for: sessionID)
                    await Task.yield()
                    scrollToBottom(using: proxy, animated: false)
                }
                model.loadTranscript(for: sessionID)
            }
            .onDisappear {
                cancelJumpToTop()
                scrollStorage.cancelQuickScrollAutoHide()
            }
        }
        .background(Color.remoteChatBackground.ignoresSafeArea())
        .navigationTitle(session?.title ?? title)
    }

    @ViewBuilder
    private func transcriptScrollView(proxy: ScrollViewProxy) -> some View {
        if #available(iOS 18.0, *) {
            RemoteTranscriptScrollContainer18(
                sessionID: sessionID,
                scrollStorage: scrollStorage,
                onGeometryChange: { old, new, scrollToY, scrollToEdge in
                    handleGeometryChange18(
                        old: old,
                        new: new,
                        scrollToY: scrollToY,
                        scrollToEdge: scrollToEdge,
                        proxy: proxy
                    )
                },
                onPhaseChange: { previous, current, metrics in
                    handlePhaseChange18(
                        previous: previous,
                        current: current,
                        metrics: metrics,
                        proxy: proxy
                    )
                }
            ) {
                transcriptScrollContent()
            }
        } else {
            ScrollView {
                transcriptScrollContent()
            }
            .onPreferenceChange(RemoteTranscriptBottomPreferenceKey.self) { bottom in
                scrollStorage.transcriptBottom = bottom
                updatePositionDuringDrag(isDragging: isTrackingDrag)
            }
            .simultaneousGesture(
                DragGesture()
                    .updating($isTrackingDrag) { _, isDragging, _ in isDragging = true }
                    .onChanged { value in
                        scrollStorage.isUserScrolling = true
                        scrollStorage.isUserInteracting = true
                        scrollStorage.clearProgrammaticBottomScroll()
                        scrollStorage.cancelQuickScrollAutoHide()
                        if quickScroll.isJumpingToTop, value.translation.height < -6 {
                            cancelJumpToTop()
                        }
                        updatePositionDuringDrag(isDragging: true)
                        if quickScroll.isScrollable || quickScroll.hasMoreOlder {
                            quickScroll.setUserScrolling(true)
                        }
                    }
                    .onEnded { _ in
                        scrollStorage.isUserScrolling = false
                        scrollStorage.isUserInteracting = false
                        updatePositionDuringDrag(isDragging: true)
                        quickScroll.setUserScrolling(false)
                        if !quickScroll.isJumpingToTop {
                            scheduleQuickScrollAutoHide()
                        }
                    }
            )
        }
    }

    private func transcriptScrollContent() -> some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            Color.clear
                .frame(height: 1)
                .accessibilityHidden(true)
                .id("transcript-top")

            olderPageControl()

            if items.isEmpty {
                emptyTranscript
            } else {
                ForEach(presentation) { element in
                    presentationView(element)
                }
            }

            if let runNoticeState {
                RemoteRunNotice(state: runNoticeState, activity: session?.latestMeaningfulActivity)
                    .id("run-notice")
            }

            if let session, let interaction = session.pendingInteraction {
                RemoteInteractionCard(session: session, interaction: interaction)
                    .id("pending-interaction-\(interaction.id)")
            }

            Color.clear
                .frame(height: 1)
                .background {
                    if #unavailable(iOS 18.0) {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: RemoteTranscriptBottomPreferenceKey.self,
                                value: geometry.frame(in: .named("transcript-scroll-space")).maxY
                            )
                        }
                    }
                }
                .accessibilityHidden(true)
                .id("transcript-bottom")
        }
        .padding(.horizontal, 10)
        .padding(.top, 5)
        .frame(maxWidth: RemoteConversationLayout.maxWidth)
        .frame(maxWidth: .infinity)
    }

    @available(iOS 18.0, *)
    private func handleGeometryChange18(
        old: RemoteTranscriptScrollMetrics,
        new: RemoteTranscriptScrollMetrics,
        scrollToY: (CGFloat) -> Void,
        scrollToEdge: (Edge) -> Void,
        proxy: ScrollViewProxy
    ) {
        scrollStorage.lastDistanceFromTop = new.distanceFromTop
        scrollStorage.lastViewportHeight = new.viewportHeight

        if new.contentHeight > old.contentHeight + 0.5 {
            if !scrollStorage.isUserScrolling {
                if scrollStorage.consumeTopPinAfterPrepend() {
                    scrollToEdge(.top)
                    return
                }
                if quickScroll.isJumpingToTop {
                    scrollToEdge(.top)
                    return
                }
            }
            if follow.followsLatest,
               !quickScroll.isJumpingToTop,
               scrollStorage.consumeBottomPinAfterPrepend()
            {
                scrollToEdge(.bottom)
                return
            }
            if !follow.followsLatest,
               !quickScroll.isJumpingToTop,
               scrollStorage.consumePrependCompensationPass()
            {
                let heightDelta = new.contentHeight - old.contentHeight
                if scrollStorage.isUserScrolling {
                    // Never call scrollTo(y:) mid-drag or mid-deceleration; defer until scroll settles.
                    scrollStorage.deferPrependCompensation(heightDelta: heightDelta)
                } else {
                    let targetY = RemoteTranscriptAutoPrefetchPolicy.compensatedPrependY(
                        contentOffsetY: new.contentOffsetY,
                        topInset: new.topInset,
                        bottomInset: new.bottomInset,
                        viewportHeight: new.viewportHeight,
                        oldContentHeight: old.contentHeight,
                        newContentHeight: new.contentHeight
                    )
                    scrollToY(targetY)
                    return
                }
            }
        }

        let hasMore = transcriptStore.transcriptHasMore(for: sessionID)
        syncQuickScrollGeometry(
            isScrollable: new.isScrollable,
            isNearTop: new.isNearTop,
            isNearBottom: new.isNearBottom,
            hasMoreOlder: hasMore
        )

        if quickScroll.isJumpingToTop,
           scrollStorage.isUserScrolling,
           new.contentOffsetY > old.contentOffsetY + 2
        {
            cancelJumpToTop()
        }

        if old.isNearBottom != new.isNearBottom
            || (scrollStorage.isUserScrolling && !new.isNearBottom && follow.followsLatest)
        {
            follow.updatePosition(isNearBottom: new.isNearBottom, duringUserScroll: scrollStorage.isUserScrolling)
            if !follow.followsLatest {
                scrollStorage.wantsFollowAfterScroll = false
            }
        }
        if old.contentHeight != new.contentHeight
            || old.viewportHeight != new.viewportHeight
            || old.bottomInset != new.bottomInset
        {
            followLatest(using: proxy)
        }

        let isScrollingUp = new.contentOffsetY < old.contentOffsetY
            && scrollStorage.isUserScrolling
            && !new.isNearBottom

        if RemoteTranscriptAutoPrefetchPolicy.shouldResetRetryGate(
            distanceFromTop: new.distanceFromTop,
            viewportHeight: new.viewportHeight,
            isScrollingUp: isScrollingUp
        ) {
            scrollStorage.requireLeavingTopBeforeAutoRetry = false
        }

        guard !quickScroll.isJumpingToTop else { return }
        if RemoteTranscriptAutoPrefetchPolicy.shouldPrefetch(
            trigger: .scrollMetrics(
                distanceFromTop: new.distanceFromTop,
                viewportHeight: new.viewportHeight,
                isScrollingUp: isScrollingUp,
                followsLatest: follow.followsLatest
            ),
            didInitialScroll: didInitialScroll,
            isConnected: connectionSupervisor.connectionState == .connected,
            hasMore: hasMore,
            olderPageState: timeline?.olderPageState ?? .idle,
            allowRetryAfterFailure: !scrollStorage.requireLeavingTopBeforeAutoRetry
        ) {
            requestOlderPage()
        }
    }

    @available(iOS 18.0, *)
    private func handlePhaseChange18(
        previous: ScrollPhase,
        current: ScrollPhase,
        metrics: RemoteTranscriptScrollMetrics,
        proxy: ScrollViewProxy
    ) {
        let nowUserScrolling = current == .interacting || current == .decelerating
        let wasUserScrolling = previous == .interacting || previous == .decelerating
        scrollStorage.isUserScrolling = nowUserScrolling
        scrollStorage.isUserInteracting = current == .interacting

        let hasMore = transcriptStore.transcriptHasMore(for: sessionID)
        if nowUserScrolling {
            scrollStorage.clearProgrammaticBottomScroll()
        }
        syncQuickScrollGeometry(
            isScrollable: metrics.isScrollable,
            isNearTop: metrics.isNearTop,
            isNearBottom: metrics.isNearBottom,
            hasMoreOlder: hasMore
        )

        if nowUserScrolling {
            if !wasUserScrolling || current == .interacting {
                follow.updatePosition(
                    isNearBottom: metrics.isNearBottom,
                    duringUserScroll: true
                )
                if !follow.followsLatest {
                    scrollStorage.wantsFollowAfterScroll = false
                }
            }
            scrollStorage.cancelQuickScrollAutoHide()
            if !quickScroll.isUserScrolling || ((metrics.isScrollable || hasMore) && !quickScroll.isTemporarilyVisible) {
                quickScroll.setUserScrolling(true)
            }
        } else if wasUserScrolling {
            follow.updatePosition(
                isNearBottom: metrics.isNearBottom,
                duringUserScroll: true
            )
            quickScroll.setUserScrolling(false)
            if !quickScroll.isJumpingToTop {
                scheduleQuickScrollAutoHide()
            }
            let deferredDelta = scrollStorage.consumeDeferredPrependCompensationDelta()
            if deferredDelta > 0.5,
               !follow.followsLatest,
               !quickScroll.isJumpingToTop,
               !metrics.isNearBottom
            {
                let targetY = RemoteTranscriptAutoPrefetchPolicy.compensatedPrependY(
                    contentOffsetY: metrics.contentOffsetY,
                    topInset: metrics.topInset,
                    bottomInset: metrics.bottomInset,
                    viewportHeight: metrics.viewportHeight,
                    oldContentHeight: max(0, metrics.contentHeight - deferredDelta),
                    newContentHeight: metrics.contentHeight
                )
                scrollStorage.scrollToY18?(targetY)
            }
            if scrollStorage.wantsFollowAfterScroll {
                scrollStorage.wantsFollowAfterScroll = false
                if follow.followsLatest {
                    followLatest(using: proxy)
                }
            }
        }
    }

    private func syncQuickScrollGeometry(
        isScrollable: Bool,
        isNearTop: Bool,
        isNearBottom: Bool,
        hasMoreOlder: Bool
    ) {
        let effectiveIsNearBottom = (scrollStorage.isProgrammaticBottomScrollInFlight && !scrollStorage.isUserScrolling)
            ? true
            : isNearBottom
        if quickScroll.isScrollable != isScrollable
            || quickScroll.isNearTop != isNearTop
            || quickScroll.isNearBottom != effectiveIsNearBottom
            || quickScroll.hasMoreOlder != hasMoreOlder
        {
            quickScroll.updateScrollGeometry(
                isScrollable: isScrollable,
                isNearTop: isNearTop,
                isNearBottom: effectiveIsNearBottom,
                hasMoreOlder: hasMoreOlder
            )
        }
    }

    private func scheduleQuickScrollAutoHide() {
        scrollStorage.scheduleQuickScrollAutoHide {
            if reduceMotion {
                quickScroll.hideAfterInactivity()
            } else {
                withAnimation(.easeOut(duration: 0.22)) {
                    quickScroll.hideAfterInactivity()
                }
            }
        }
    }

    private func updatePositionDuringDrag(isDragging: Bool) {
        let viewportBottom = scrollStorage.viewportBottom
        guard viewportBottom > 0 else { return }
        let nearBottom = scrollStorage.transcriptBottom.map {
            $0 - viewportBottom <= RemoteTranscriptFollowState.bottomTolerance
        } ?? false
        let nearTop = items.first.map { scrollStorage.visibleItemIDs.contains($0.id) } ?? true
        let scrollable = !(nearTop && nearBottom)
        syncQuickScrollGeometry(
            isScrollable: scrollable,
            isNearTop: nearTop,
            isNearBottom: nearBottom,
            hasMoreOlder: transcriptStore.transcriptHasMore(for: sessionID)
        )
        follow.updatePosition(isNearBottom: nearBottom, duringUserScroll: isDragging)
    }

    private func followLatest(using proxy: ScrollViewProxy) {
        guard follow.followsLatest, !isTrackingDrag else { return }
        if scrollStorage.isUserScrolling {
            scrollStorage.wantsFollowAfterScroll = true
            return
        }
        scrollStorage.scheduleFollowScroll(
            reduceMotion: reduceMotion,
            shouldFollow: {
                follow.followsLatest && !scrollStorage.isUserScrolling && !isTrackingDrag
            },
            perform: { animated in
                scrollToBottom(using: proxy, animated: animated, duration: 0.18)
            }
        )
    }

    private func maybeTriggerWarmPrefetch() {
        guard timeline?.hasLoadedTranscript == true,
              timeline?.initialLoadState == .idle
        else { return }
        let didWarmPrefetch = scrollStorage.didWarmPrefetchForSession
            || transcriptStore.hasCompletedWarmPrefetch(for: sessionID)
        guard RemoteTranscriptAutoPrefetchPolicy.shouldPrefetch(
            trigger: .warmInitial(
                followsLatest: follow.followsLatest,
                didWarmPrefetch: didWarmPrefetch
            ),
            didInitialScroll: didInitialScroll,
            isConnected: connectionSupervisor.connectionState == .connected,
            hasMore: transcriptStore.transcriptHasMore(for: sessionID),
            olderPageState: timeline?.olderPageState ?? .idle
        ) else { return }
        scrollStorage.didWarmPrefetchForSession = true
        requestOlderPage()
        if transcriptStore.timeline(for: sessionID)?.olderPageState == .loading {
            transcriptStore.markWarmPrefetchCompleted(for: sessionID)
        }
    }

    private func requestOlderPage() {
        if #unavailable(iOS 18.0) {
            let visibleAnchor = items.first(where: { scrollStorage.visibleItemIDs.contains($0.id) })?.id
            prependAnchorID = visibleAnchor ?? items.first?.id
        }
        model.loadMoreTranscript(for: sessionID)
        if transcriptStore.timeline(for: sessionID)?.olderPageState != .loading {
            prependAnchorID = nil
        }
    }

    private func handleFallbackElementAppear(_ element: RemoteTranscriptPresentationElement) {
        if #unavailable(iOS 18.0) {
            guard !quickScroll.isJumpingToTop else { return }
            guard let index = presentation
                .prefix(RemoteTranscriptAutoPrefetchPolicy.fallbackTopAppearThreshold)
                .firstIndex(where: { $0.id == element.id })
            else { return }
            if RemoteTranscriptAutoPrefetchPolicy.shouldPrefetch(
                trigger: .fallbackTopAppear(elementIndex: index),
                didInitialScroll: didInitialScroll,
                isConnected: connectionSupervisor.connectionState == .connected,
                hasMore: transcriptStore.transcriptHasMore(for: sessionID),
                olderPageState: timeline?.olderPageState ?? .idle,
                allowRetryAfterFailure: !scrollStorage.requireLeavingTopBeforeAutoRetry
            ) {
                requestOlderPage()
            }
        }
    }

    private func scrollToBottom(using proxy: ScrollViewProxy, animated: Bool, duration: Double = 0.22) {
        if #available(iOS 18.0, *) {
            scrollStorage.scrollToEdge18?(.bottom, animated && !reduceMotion, duration)
        } else if animated && !reduceMotion {
            withAnimation(.easeOut(duration: duration)) {
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
        }
    }

    private func scrollToTop(using proxy: ScrollViewProxy, animated: Bool, duration: Double = 0.22) {
        if #available(iOS 18.0, *) {
            scrollStorage.scrollToEdge18?(.top, animated && !reduceMotion, duration)
        } else if animated && !reduceMotion {
            withAnimation(.easeOut(duration: duration)) {
                proxy.scrollTo("transcript-top", anchor: .top)
            }
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo("transcript-top", anchor: .top)
            }
        }
    }

    private func pinToTop(using proxy: ScrollViewProxy) {
        scrollToTop(using: proxy, animated: false)
    }

    private func jumpToTop(using proxy: ScrollViewProxy) {
        if quickScroll.isJumpingToTop {
            cancelJumpToTop()
            return
        }
        follow.pauseFollowing()
        scrollStorage.wantsFollowAfterScroll = false
        scrollStorage.clearPendingPrependStates()
        scrollStorage.clearProgrammaticBottomScroll()
        scrollStorage.cancelQuickScrollAutoHide()

        scrollToTop(using: proxy, animated: true, duration: 0.22)

        guard transcriptStore.transcriptHasMore(for: sessionID),
              connectionSupervisor.connectionState == .connected
        else {
            scheduleQuickScrollAutoHide()
            return
        }

        quickScroll.beginJumpToTop()
        let maxJumpPages = 25
        scrollStorage.startJumpToTop {
            defer {
                if quickScroll.isJumpingToTop {
                    quickScroll.cancelJumpToTop()
                    scheduleQuickScrollAutoHide()
                }
            }
            var pagesLoaded = 0
            while !Task.isCancelled,
                  quickScroll.isJumpingToTop,
                  connectionSupervisor.connectionState == .connected,
                  transcriptStore.transcriptHasMore(for: sessionID),
                  pagesLoaded < maxJumpPages
            {
                let previousCount = items.count
                let previousCursor = transcriptStore.timeline(for: sessionID)?.olderCursor
                let previousLegacy = transcriptStore.timeline(for: sessionID)?.legacyNextSequenceIndex

                scrollStorage.armTopPinAfterPrepend()
                if !transcriptStore.hasActiveTask(for: sessionID, kind: .older) {
                    model.loadMoreTranscript(for: sessionID)
                }
                guard transcriptStore.hasActiveTask(for: sessionID, kind: .older) else { break }

                await transcriptStore.waitForActiveOlderPageLoad(for: sessionID)

                guard !Task.isCancelled,
                      quickScroll.isJumpingToTop,
                      connectionSupervisor.connectionState == .connected
                else { break }

                if case .failed = transcriptStore.timeline(for: sessionID)?.olderPageState {
                    break
                }

                // Re-arm right before the loop may exit (e.g. final page sets hasOlder = false)
                // so handleItemsChanged and handleGeometryChange18 pin to .top after layout.
                scrollStorage.armTopPinAfterPrepend()
                pinToTop(using: proxy)

                let updatedTimeline = transcriptStore.timeline(for: sessionID)
                let madeProgress = items.count != previousCount
                    || updatedTimeline?.olderCursor != previousCursor
                    || updatedTimeline?.legacyNextSequenceIndex != previousLegacy
                guard madeProgress else { break }

                pagesLoaded += 1
                await Task.yield()
            }
        }
    }

    private func cancelJumpToTop() {
        scrollStorage.cancelJumpToTop()
        scrollStorage.clearPendingPrependStates()
        if quickScroll.isJumpingToTop {
            quickScroll.cancelJumpToTop()
            scheduleQuickScrollAutoHide()
        }
    }

    private func jumpToBottom(using proxy: ScrollViewProxy) {
        scrollStorage.cancelJumpToTop()
        scrollStorage.clearPendingPrependStates()
        scrollStorage.wantsFollowAfterScroll = false
        scrollStorage.beginProgrammaticBottomScroll(
            duration: reduceMotion ? .milliseconds(80) : .milliseconds(320)
        )
        follow.resumeFollowing()
        quickScroll.handleJumpToBottom()

        scrollToBottom(using: proxy, animated: true, duration: 0.22)
        scheduleQuickScrollAutoHide()
    }

    @ViewBuilder
    private func quickScrollOverlay(proxy: ScrollViewProxy) -> some View {
        let transition: AnyTransition = reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.92, anchor: .bottomTrailing))

        Group {
            if quickScroll.isVisible {
                if quickScroll.showsCompactNewActivityPill {
                    Button {
                        jumpToBottom(using: proxy)
                    } label: {
                        HStack(spacing: 5) {
                            Text("New")
                                .font(.caption.weight(.semibold))
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.16), radius: 8, y: 3)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                    .accessibilityLabel("Jump to new activity")
                    .transition(transition)
                } else {
                    VStack(spacing: 0) {
                        if quickScroll.showsTopButton {
                            Button {
                                jumpToTop(using: proxy)
                            } label: {
                                Group {
                                    if quickScroll.isJumpingToTop {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(.primary)
                                    } else {
                                        Image(systemName: "arrow.up.to.line")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Color.primary.opacity(0.82))
                                    }
                                }
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(quickScroll.isJumpingToTop ? "Stop scrolling to top" : "Scroll to top")
                            .accessibilityHint(
                                quickScroll.isJumpingToTop
                                    ? "Stops loading earlier messages"
                                    : (quickScroll.hasMoreOlder ? "Loads earlier messages to the beginning of the conversation" : "")
                            )
                        }

                        if quickScroll.showsTopButton && quickScroll.showsBottomButton {
                            Rectangle()
                                .fill(Color.primary.opacity(0.12))
                                .frame(width: 22, height: 0.5)
                        }

                        if quickScroll.showsBottomButton {
                            Button {
                                jumpToBottom(using: proxy)
                            } label: {
                                Image(systemName: "arrow.down.to.line")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(
                                        quickScroll.showsNewActivity ? Color.accentColor : Color.primary.opacity(0.82)
                                    )
                                    .overlay(alignment: .topTrailing) {
                                        if quickScroll.showsNewActivity {
                                            Circle()
                                                .fill(Color.accentColor)
                                                .frame(width: 6, height: 6)
                                                .offset(x: 5, y: -4)
                                        }
                                    }
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(quickScroll.showsNewActivity ? "Jump to new activity" : "Scroll to bottom")
                        }
                    }
                    .background {
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                            )
                            .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
                            .frame(width: 38)
                            .padding(.vertical, 2)
                    }
                    .transition(transition)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: quickScroll)
    }

    private var showsOlderPageLoadingOverlay: Bool {
        guard case .loading = timeline?.olderPageState,
              connectionSupervisor.connectionState == .connected
        else { return false }
        return !follow.followsLatest || quickScroll.isJumpingToTop
    }

    @ViewBuilder
    private var olderPageLoadingOverlay: some View {
        Group {
            if showsOlderPageLoadingOverlay {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Loading earlier…")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.08), radius: 6, y: 2)
                .padding(.top, 8)
                .accessibilityLabel("Loading earlier messages")
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsOlderPageLoadingOverlay)
    }

    @ViewBuilder
    private func olderPageControl() -> some View {
        if case .failed = timeline?.olderPageState,
           connectionSupervisor.connectionState == .connected,
           transcriptStore.transcriptHasMore(for: sessionID)
        {
            Button {
                scrollStorage.requireLeavingTopBeforeAutoRetry = false
                requestOlderPage()
            } label: {
                Text("Couldn't load earlier · Retry")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Retry loading earlier messages")
        } else if !items.isEmpty,
                  quickScroll.isScrollable,
                  timeline?.hasLoadedTranscript == true,
                  !transcriptStore.transcriptHasMore(for: sessionID)
        {
            Text("Beginning of conversation")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }

    private var transcriptState: RemoteTranscriptPresentationState {
        let currentTimeline = timeline ?? RemoteTranscriptTimelineState()
        return currentTimeline.presentationState(
            isConnected: connectionSupervisor.connectionState == .connected,
            isRecovering: connectionSupervisor.isRecovering
        )
    }

    private var emptyTranscript: some View {
        Group {
            switch transcriptState {
            case .messages:
                EmptyView()
            case .loading:
                ProgressView("Loading conversation…")
            case .waitingForMac:
                ProgressView("Waiting for Mac…")
            case .reconnect:
                ContentUnavailableView {
                    Label("Mac is offline", systemImage: "wifi.slash")
                } actions: {
                    Button("Reconnect", action: model.retryConnection)
                }
            case let .failed(message):
                ContentUnavailableView {
                    Label("Conversation unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Retry") { model.retryTranscript(for: sessionID) }
                }
            case .empty:
                ContentUnavailableView(
                    "No messages yet",
                    systemImage: "text.bubble",
                    description: Text("The conversation will appear as the Mac reports it.")
                )
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func presentationView(_ element: RemoteTranscriptPresentationElement) -> some View {
        switch element {
        case let .narrative(item, semantic):
            RemoteNarrativeRow(sessionID: sessionID, item: item, semantic: semantic)
                .id(item.id)
                .onAppear {
                    scrollStorage.visibleItemIDs.insert(item.id)
                    handleFallbackElementAppear(element)
                }
                .onDisappear { scrollStorage.visibleItemIDs.remove(item.id) }
        case let .activityGroup(groupItems, exceptional):
            RemoteActivityGroupView(
                sessionID: sessionID,
                items: groupItems,
                exceptional: exceptional,
                isExpanded: exceptional != expandedGroupIDs.contains(element.id),
                expandedDetailIDs: $expandedDetailIDs,
                onToggleGroup: {
                    if expandedGroupIDs.contains(element.id) {
                        expandedGroupIDs.remove(element.id)
                    } else {
                        expandedGroupIDs.insert(element.id)
                    }
                },
                onToggleDetails: { item in
                    if expandedDetailIDs.contains(item.id) {
                        expandedDetailIDs.remove(item.id)
                    } else {
                        expandedDetailIDs.insert(item.id)
                        let detailState = transcriptStore.transcriptDetailStates[item.id]
                        if item.detail == nil, detailState != .loaded, detailState != .loading, item.detailAvailable {
                            model.loadTranscriptDetails(for: sessionID, itemID: item.id)
                        }
                    }
                },
                onLoadDetails: { item in model.loadTranscriptDetails(for: sessionID, itemID: item.id) }
            )
            .id(groupItems.first?.id)
            .onAppear {
                groupItems.forEach { scrollStorage.visibleItemIDs.insert($0.id) }
                handleFallbackElementAppear(element)
            }
            .onDisappear { groupItems.forEach { scrollStorage.visibleItemIDs.remove($0.id) } }
        }
    }

    private func handleItemsChanged(
        oldItems: [RemoteTranscriptItem],
        newItems: [RemoteTranscriptItem],
        proxy: ScrollViewProxy
    ) {
        guard !newItems.isEmpty else { return }
        let hasMore = transcriptStore.transcriptHasMore(for: sessionID)
        if quickScroll.hasMoreOlder != hasMore {
            quickScroll.hasMoreOlder = hasMore
        }

        if !didInitialScroll {
            didInitialScroll = true
            DispatchQueue.main.async {
                scrollToBottom(using: proxy, animated: false)
            }
            maybeTriggerWarmPrefetch()
            return
        }

        if RemoteTranscriptScrollStorage.isOlderPagePrepend(oldItems: oldItems, newItems: newItems) {
            if quickScroll.isJumpingToTop || scrollStorage.isTopPinAfterPrependArmed {
                scrollStorage.armTopPinAfterPrepend()
                if #unavailable(iOS 18.0) {
                    DispatchQueue.main.async {
                        guard scrollStorage.consumeTopPinAfterPrepend(), !scrollStorage.isUserScrolling else { return }
                        pinToTop(using: proxy)
                    }
                }
                return
            }
            if follow.followsLatest {
                scrollStorage.armBottomPinAfterPrepend()
                if #unavailable(iOS 18.0) {
                    DispatchQueue.main.async {
                        guard follow.followsLatest, !quickScroll.isJumpingToTop else { return }
                        scrollToBottom(using: proxy, animated: false)
                    }
                }
                return
            }
            if #available(iOS 18.0, *) {
                scrollStorage.armPrependCompensation()
            } else {
                let anchor = prependAnchorID
                    ?? oldItems.first(where: { scrollStorage.visibleItemIDs.contains($0.id) })?.id
                    ?? oldItems.first?.id
                prependAnchorID = nil
                if let anchor {
                    DispatchQueue.main.async {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            proxy.scrollTo(anchor, anchor: .top)
                        }
                    }
                }
            }
            return
        }

        let update = RemoteTranscriptViewportUpdate.classify(oldItems: oldItems, newItems: newItems)
        if follow.receive(update) { followLatest(using: proxy) }
    }
}

@available(iOS 18.0, *)
private struct RemoteTranscriptScrollContainer18<Content: View>: View {
    let sessionID: UUID
    let scrollStorage: RemoteTranscriptScrollStorage
    let onGeometryChange: (
        _ old: RemoteTranscriptScrollMetrics,
        _ new: RemoteTranscriptScrollMetrics,
        _ scrollToY: (CGFloat) -> Void,
        _ scrollToEdge: (Edge) -> Void
    ) -> Void
    let onPhaseChange: (
        _ previous: ScrollPhase,
        _ current: ScrollPhase,
        _ metrics: RemoteTranscriptScrollMetrics
    ) -> Void
    @ViewBuilder let content: () -> Content

    @State private var scrollPosition = ScrollPosition(edge: .bottom)

    var body: some View {
        ScrollView {
            content()
        }
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(
            for: RemoteTranscriptScrollMetrics.self,
            of: { RemoteTranscriptScrollMetrics($0) }
        ) { old, new in
            onGeometryChange(
                old,
                new,
                { y in
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        scrollPosition.scrollTo(y: y)
                    }
                },
                { edge in
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        scrollPosition.scrollTo(edge: edge)
                    }
                }
            )
        }
        .onScrollPhaseChange { previous, current, context in
            onPhaseChange(previous, current, RemoteTranscriptScrollMetrics(context.geometry))
        }
        .onAppear {
            registerScrollers()
        }
        .onChange(of: sessionID) { _, _ in
            registerScrollers()
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scrollPosition = ScrollPosition(edge: .bottom)
            }
        }
    }

    private func registerScrollers() {
        scrollStorage.scrollToEdge18 = { edge, animated, duration in
            if animated {
                withAnimation(.easeOut(duration: duration)) {
                    scrollPosition.scrollTo(edge: edge)
                }
            } else {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    scrollPosition.scrollTo(edge: edge)
                }
            }
        }
        scrollStorage.scrollToY18 = { y in
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scrollPosition.scrollTo(y: y)
            }
        }
    }
}

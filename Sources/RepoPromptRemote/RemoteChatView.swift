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
    @State private var scrollStorage = RemoteTranscriptScrollStorage()
    @GestureState private var isTrackingDrag = false
    @State private var prependAnchorID: UUID?
    @State private var firstItemIDBeforePrepend: UUID?
    @State private var itemCountBeforePrepend = 0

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
            trackScrolling(ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    olderPageControl(proxy: proxy)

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
            }, proxy: proxy)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: items) { oldItems, newItems in
                handleItemsChanged(oldItems: oldItems, newItems: newItems, proxy: proxy)
            }
            .onChange(of: timeline?.olderPageState) { oldState, newState in
                if case .failed = newState {
                    prependAnchorID = nil
                    firstItemIDBeforePrepend = nil
                } else if oldState == .loading,
                          newState != .loading,
                          items.first?.id == firstItemIDBeforePrepend
                {
                    prependAnchorID = nil
                    firstItemIDBeforePrepend = nil
                }
            }
            .onChange(of: connectionSupervisor.connectionState) { _, state in
                if state != .connected {
                    prependAnchorID = nil
                    firstItemIDBeforePrepend = nil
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
                        .frame(maxWidth: RemoteConversationLayout.maxWidth)
                        .overlay(alignment: .bottomTrailing) {
                            if follow.showsNewActivity {
                                Button {
                                    follow.resumeFollowing()
                                    scrollStorage.wantsFollowAfterScroll = false
                                    if reduceMotion {
                                        proxy.scrollTo("transcript-bottom", anchor: .bottom)
                                    } else {
                                        withAnimation(.easeOut(duration: 0.2)) {
                                            proxy.scrollTo("transcript-bottom", anchor: .bottom)
                                        }
                                    }
                                } label: {
                                    Label("New activity", systemImage: "arrow.down")
                                        .font(.footnote.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .foregroundStyle(.white)
                                        .background(Color.accentColor, in: Capsule())
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .padding(.trailing, 14)
                                .accessibilityLabel("Jump to new activity")
                            }
                        }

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
                prependAnchorID = nil
                firstItemIDBeforePrepend = nil
                itemCountBeforePrepend = 0
                scrollStorage.reset()
                if !items.isEmpty {
                    didInitialScroll = true
                    await Task.yield()
                    proxy.scrollTo("transcript-bottom", anchor: .bottom)
                }
                model.loadTranscript(for: sessionID)
            }
        }
        .background(Color.remoteChatBackground.ignoresSafeArea())
        .navigationTitle(session?.title ?? title)
    }

    @ViewBuilder
    private func trackScrolling<Content: View>(_ content: Content, proxy: ScrollViewProxy) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: RemoteTranscriptScrollMetrics.self, of: RemoteTranscriptScrollMetrics.init) { old, new in
                    if old.isNearBottom != new.isNearBottom {
                        follow.updatePosition(isNearBottom: new.isNearBottom, duringUserScroll: scrollStorage.isUserScrolling)
                    }
                    if old.contentHeight != new.contentHeight || old.viewportHeight != new.viewportHeight || old.bottomInset != new.bottomInset {
                        followLatest(using: proxy)
                    }
                }
                .onScrollPhaseChange { previous, current, context in
                    scrollStorage.isUserScrolling = current == .interacting || current == .decelerating
                    if previous == .interacting || previous == .decelerating {
                        follow.updatePosition(
                            isNearBottom: RemoteTranscriptScrollMetrics(context.geometry).isNearBottom,
                            duringUserScroll: true
                        )
                        if !scrollStorage.isUserScrolling, scrollStorage.wantsFollowAfterScroll {
                            scrollStorage.wantsFollowAfterScroll = false
                            followLatest(using: proxy)
                        }
                    }
                }
        } else {
            content
                .onPreferenceChange(RemoteTranscriptBottomPreferenceKey.self) { bottom in
                    scrollStorage.transcriptBottom = bottom
                    updatePositionDuringDrag(isDragging: isTrackingDrag)
                }
                .simultaneousGesture(
                    DragGesture()
                        .updating($isTrackingDrag) { _, isDragging, _ in isDragging = true }
                        .onEnded { _ in updatePositionDuringDrag(isDragging: true) }
                )
        }
    }

    private func updatePositionDuringDrag(isDragging: Bool) {
        let viewportBottom = scrollStorage.viewportBottom
        guard viewportBottom > 0 else { return }
        let nearBottom = scrollStorage.transcriptBottom.map {
            $0 - viewportBottom <= RemoteTranscriptFollowState.bottomTolerance
        } ?? false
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
            perform: {
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
        )
    }

    @ViewBuilder
    private func olderPageControl(proxy: ScrollViewProxy) -> some View {
        if case .loading = timeline?.olderPageState, connectionSupervisor.connectionState == .connected {
            ProgressView("Loading earlier activity…")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        } else if transcriptStore.transcriptHasMore(for: sessionID) {
            Button {
                let visibleAnchor = items.first(where: { scrollStorage.visibleItemIDs.contains($0.id) })?.id
                prependAnchorID = visibleAnchor ?? items.first?.id
                firstItemIDBeforePrepend = items.first?.id
                itemCountBeforePrepend = items.count
                model.loadMoreTranscript(for: sessionID)
                if transcriptStore.timeline(for: sessionID)?.olderPageState != .loading {
                    prependAnchorID = nil
                    firstItemIDBeforePrepend = nil
                }
            } label: {
                Label("Load earlier", systemImage: "arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityHint("Keeps the current message in place while older messages are inserted above it.")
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
                .onAppear { scrollStorage.visibleItemIDs.insert(item.id) }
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
            .onAppear { groupItems.forEach { scrollStorage.visibleItemIDs.insert($0.id) } }
            .onDisappear { groupItems.forEach { scrollStorage.visibleItemIDs.remove($0.id) } }
        }
    }

    private func handleItemsChanged(
        oldItems: [RemoteTranscriptItem],
        newItems: [RemoteTranscriptItem],
        proxy: ScrollViewProxy
    ) {
        guard !newItems.isEmpty else { return }
        if let anchor = prependAnchorID, timeline?.olderPageState != .loading {
            let previousFirst = firstItemIDBeforePrepend
            prependAnchorID = nil
            firstItemIDBeforePrepend = nil
            if newItems.count > itemCountBeforePrepend, newItems.first?.id != previousFirst {
                DispatchQueue.main.async {
                    proxy.scrollTo(anchor, anchor: .top)
                }
                return
            }
        }
        if !didInitialScroll {
            didInitialScroll = true
            DispatchQueue.main.async { proxy.scrollTo("transcript-bottom", anchor: .bottom) }
            return
        }

        let update = RemoteTranscriptViewportUpdate.classify(oldItems: oldItems, newItems: newItems)
        if follow.receive(update) { followLatest(using: proxy) }
    }
}

import Foundation
import Observation
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol

enum RemotePendingSessionRouteResolver {
    static func workspaceID(
        for sessionID: UUID,
        provisionalRoutes: [RemoteProvisionalSessionRoute],
        sessions: [RemoteSessionSummary],
        historyEntries: [RemoteHistoryEntry]
    ) -> String? {
        provisionalRoutes.first(where: { $0.sessionID == sessionID })?.workspaceID
            ?? sessions.first(where: { $0.sessionID == sessionID })?.workspaceID
            ?? historyEntries.first(where: { $0.id == sessionID })?.workspaceID
    }
}

struct RemoteProvisionalSessionRoute: Equatable {
    let sessionID: UUID
    let workspaceID: String
    let title: String
    let runState: RemoteRunState
    let createdAt: Date

    static func acceptedStart(
        response: RemoteCommandResponse,
        request: RemoteCommandRequest,
        now: Date = Date()
    ) -> Self? {
        guard response.accepted,
              request.operation == .startRun,
              let sessionID = response.sessionID,
              let workspaceID = response.workspaceID ?? request.workspaceID
        else { return nil }
        return Self(
            sessionID: sessionID,
            workspaceID: workspaceID,
            title: "New chat",
            runState: response.runState ?? .opening,
            createdAt: now
        )
    }
}

struct RemoteWorkspaceHistory: Equatable {
    enum Phase: Equatable {
        case loading
        case loaded
        case limited
        case failed
    }

    var entries: [RemoteHistoryEntry] = []
    var phase: Phase = .loading
    var nextCursor: RemoteHistoryCursor?
    var hasMore = false

    static func loadPage(
        workspaceID: UUID,
        before: RemoteHistoryCursor? = nil,
        existing: RemoteWorkspaceHistory? = nil,
        limit: Int = 100,
        fetch: (RemoteHistoryRPCRequest) async throws -> RemoteHistoryPage
    ) async throws -> Self {
        let page = try await fetch(.init(limit: limit, workspaceID: workspaceID, before: before))
        try Task.checkCancellation()
        let matchingEntries = page.entries.filter { UUID(uuidString: $0.workspaceID) == workspaceID }
        if page.workspaceID == nil, before == nil {
            // Older Macs ignore workspace scope and return one global page.
            return Self(
                entries: deduplicate(matchingEntries),
                phase: page.hasMore ? .limited : .loaded,
                nextCursor: nil,
                hasMore: false
            )
        }
        guard page.workspaceID == workspaceID, matchingEntries.count == page.entries.count else {
            throw RemoteGatewayError.invalidResponse
        }

        var nextCursor: RemoteHistoryCursor?
        if page.hasMore {
            guard let last = page.entries.last, let older = page.olderCursor,
                  older == RemoteHistoryCursor(lastActivityAt: last.lastActivityAt, sessionID: last.id),
                  before.map({ older < $0 }) ?? true
            else { throw RemoteGatewayError.invalidResponse }
            nextCursor = older
        }

        let mergedEntries: [RemoteHistoryEntry]
        let resolvedNextCursor: RemoteHistoryCursor?
        let resolvedHasMore: Bool

        if before != nil, let existing {
            mergedEntries = deduplicate(existing.entries + matchingEntries)
            resolvedNextCursor = nextCursor
            resolvedHasMore = page.hasMore
        } else if let existing, !existing.entries.isEmpty, existing.phase != .limited, page.hasMore {
            let pageIDs = Set(matchingEntries.map(\.id))
            let overlaps = existing.entries.contains { pageIDs.contains($0.id) }
            if overlaps {
                mergedEntries = deduplicate(matchingEntries + existing.entries)
                resolvedNextCursor = existing.nextCursor
                resolvedHasMore = existing.hasMore
            } else {
                mergedEntries = deduplicate(matchingEntries)
                resolvedNextCursor = nextCursor
                resolvedHasMore = page.hasMore
            }
        } else {
            mergedEntries = deduplicate(matchingEntries)
            resolvedNextCursor = nextCursor
            resolvedHasMore = page.hasMore
        }

        return Self(
            entries: mergedEntries,
            phase: .loaded,
            nextCursor: resolvedNextCursor,
            hasMore: resolvedHasMore
        )
    }

    static func load(
        workspaceID: UUID,
        fetch: (RemoteHistoryRPCRequest) async throws -> RemoteHistoryPage
    ) async throws -> Self {
        var current = try await loadPage(workspaceID: workspaceID, before: nil, existing: nil, fetch: fetch)
        while current.hasMore, let cursor = current.nextCursor {
            current = try await loadPage(
                workspaceID: workspaceID,
                before: cursor,
                existing: current,
                fetch: fetch
            )
        }
        return current
    }

    private static func deduplicate(_ entries: [RemoteHistoryEntry]) -> [RemoteHistoryEntry] {
        var seen: Set<UUID> = []
        return entries.filter { seen.insert($0.id).inserted }
    }
}

struct SessionRow: Identifiable, Equatable {
    let id: UUID
    let workspaceID: String
    let title: String
    let runState: RemoteRunState
    let status: String
    let detail: String
    let isLive: Bool
    let workflow: String?
    let workflowID: String?
    let agent: String?
    let model: String?
    let reasoningEffort: String?
    let configurationControls: RemoteSessionConfigurationControls?
    let runStartedAt: Date?
    let lifecycleStage: String?
    let latestMeaningfulActivity: String?
    let pendingInteraction: RemoteInteractionSummary?
    let parentSessionID: UUID?
    let childSessionIDs: [UUID]
    let worktreeSummary: String?
    let mergeAttention: String?
    let failureSummary: String?
    let lastUpdatedAt: Date

    init(_ session: RemoteSessionSummary, selectionOverride: RemoteAgentSelection? = nil) {
        id = session.sessionID
        workspaceID = session.workspaceID
        title = session.sessionName ?? session.workflow ?? "Agent session"
        runState = session.runState
        status = session.runState.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
        detail = session.latestMeaningfulActivity ?? (session.isLive ? "Live" : "Saved session")
        isLive = session.isLive
        workflow = session.workflow
        workflowID = session.workflowID
        agent = selectionOverride?.agentID ?? session.agent
        model = selectionOverride?.modelID ?? session.model
        reasoningEffort = selectionOverride.map(\.reasoningEffort) ?? session.reasoningEffort
        configurationControls = session.configurationControls
        runStartedAt = session.runStartedAt
        lifecycleStage = session.lifecycleStage
        latestMeaningfulActivity = session.latestMeaningfulActivity
        pendingInteraction = session.pendingInteraction
        parentSessionID = session.parentSessionID
        childSessionIDs = session.childSessionIDs
        worktreeSummary = session.worktreeSummary
        mergeAttention = session.mergeAttention
        failureSummary = session.failureSummary
        lastUpdatedAt = session.lastUpdatedAt
    }
}

struct RemoteChatListItem: Identifiable, Equatable {
    let id: UUID
    let workspaceID: String
    let title: String
    let runState: RemoteRunState
    let lastActivityAt: Date
    let preview: String?
    let turnCount: Int?
    let isLive: Bool
    let liveDetail: String?
    let isProvisional: Bool

    init(historyEntry: RemoteHistoryEntry, liveSession: SessionRow?) {
        id = historyEntry.id
        workspaceID = historyEntry.workspaceID
        title = liveSession?.title ?? historyEntry.sessionName
        runState = liveSession?.runState ?? historyEntry.runState
        lastActivityAt = max(historyEntry.lastActivityAt, liveSession?.lastUpdatedAt ?? .distantPast)
        preview = historyEntry.preview
        turnCount = historyEntry.turnCount
        isLive = liveSession?.isLive == true
        liveDetail = liveSession?.detail
        isProvisional = false
    }

    init(liveSession: SessionRow) {
        id = liveSession.id
        workspaceID = liveSession.workspaceID
        title = liveSession.title
        runState = liveSession.runState
        lastActivityAt = liveSession.lastUpdatedAt
        preview = nil
        turnCount = nil
        isLive = liveSession.isLive
        liveDetail = liveSession.detail
        isProvisional = false
    }

    init(provisionalRoute: RemoteProvisionalSessionRoute) {
        id = provisionalRoute.sessionID
        workspaceID = provisionalRoute.workspaceID
        title = provisionalRoute.title
        runState = provisionalRoute.runState
        lastActivityAt = provisionalRoute.createdAt
        preview = nil
        turnCount = nil
        isLive = true
        liveDetail = "Waiting for the Mac to publish this session…"
        isProvisional = true
    }

    init(
        id: UUID,
        workspaceID: String,
        title: String,
        runState: RemoteRunState,
        lastActivityAt: Date,
        preview: String? = nil,
        turnCount: Int? = nil,
        isLive: Bool = false,
        liveDetail: String? = nil,
        isProvisional: Bool = false
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.title = title
        self.runState = runState
        self.lastActivityAt = lastActivityAt
        self.preview = preview
        self.turnCount = turnCount
        self.isLive = isLive
        self.liveDetail = liveDetail
        self.isProvisional = isProvisional
    }

    var status: String {
        runState.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
    }

    var detail: String? {
        if let liveDetail, !liveDetail.isEmpty {
            return liveDetail
        }
        if let preview, !preview.isEmpty {
            return preview
        }
        return nil
    }
}

enum RemoteChatListProjection {
    static func project(
        historyEntries: [RemoteHistoryEntry],
        sessions: [SessionRow],
        provisionalRoutes: [RemoteProvisionalSessionRoute] = [],
        workspaceID: String
    ) -> [RemoteChatListItem] {
        let entries = historyEntries.filter { $0.workspaceID == workspaceID }
        let allEntryIDs = Set(historyEntries.map(\.id))
        let liveSessionsByID = sessions.reduce(into: [UUID: SessionRow]()) { result, session in
            if let existing = result[session.id], existing.lastUpdatedAt >= session.lastUpdatedAt {
                return
            }
            result[session.id] = session
        }

        var items = entries.map { entry in
            RemoteChatListItem(historyEntry: entry, liveSession: liveSessionsByID[entry.id])
        }
        items += sessions
            .filter {
                $0.workspaceID == workspaceID
                    && $0.isLive
                    && !allEntryIDs.contains($0.id)
            }
            .map(RemoteChatListItem.init(liveSession:))

        let authoritativeIDs = Set(items.map(\.id))
        items += provisionalRoutes
            .filter { $0.workspaceID == workspaceID && !authoritativeIDs.contains($0.sessionID) }
            .map(RemoteChatListItem.init(provisionalRoute:))

        return items.sorted {
            if $0.lastActivityAt != $1.lastActivityAt {
                return $0.lastActivityAt > $1.lastActivityAt
            }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}

@MainActor @Observable
final class RemoteSessionStore {
    private(set) var snapshot: RemoteSnapshot?
    private(set) var lastSyncAt: Date?
    private(set) var workspaceHistory: [String: RemoteWorkspaceHistory] = [:]
    private(set) var unseenStateBySessionID: [UUID: RemoteSessionUnseenState] = [:]
    private(set) var provisionalSessionRoutes: [UUID: RemoteProvisionalSessionRoute] = [:]
    private(set) var selectionOverridesBySessionID: [UUID: RemoteAgentSelection] = [:]
    private(set) var pendingWorkspacePresentation: RemoteWorkspacePresentation?
    private(set) var sessions: [SessionRow] = []

    /// Incremented whenever inputs to cached `chatList` / `navigationRows` projections change.
    private var projectionVersion: UInt64 = 0

    private struct NavigationProjectionCacheKey: Hashable {
        let workspaceID: String
        let selectedSessionID: UUID?
        let sortOrder: RemoteSessionSortOrder
        let filter: RemoteSessionFilter
        let treeState: RemoteSessionTreeState
        let searchQuery: String
        let collapseTreesByDefault: Bool
    }

    @ObservationIgnored private var sessionsByID: [UUID: SessionRow] = [:]
    @ObservationIgnored private var cachedChatLists: [String: [RemoteChatListItem]] = [:]
    @ObservationIgnored private var cachedNavigationResults: [NavigationProjectionCacheKey: RemoteSessionNavigationProjectionResult] = [:]
    @ObservationIgnored private var reducer = RemoteSnapshotReducer()
    @ObservationIgnored private var hasEstablishedSnapshot = false
    @ObservationIgnored private var chatListTask: Task<Void, Never>?
    @ObservationIgnored private var loadMoreHistoryTask: Task<Void, Never>?
    @ObservationIgnored private var selectedHistoryWorkspaceID: String?
    @ObservationIgnored private(set) var visibleSessionID: UUID?

    deinit {
        chatListTask?.cancel()
        loadMoreHistoryTask?.cancel()
    }

    var authority: RemoteAppModel.Authority {
        snapshot.map { RemoteAppModel.Authority($0.authorization.defaultLevel) } ?? .observe
    }

    var workspaces: [RemoteWorkspaceSummary] {
        snapshot?.workspaces ?? []
    }

    var attentionItems: [RemoteAttentionItem] {
        snapshot?.attentionItems ?? []
    }

    var workflowCatalog: [RemoteWorkflowDescriptor] {
        snapshot?.workflowCatalog ?? []
    }

    var agentCatalog: [RemoteAgentDescriptor] {
        snapshot?.agentCatalog ?? []
    }

    var agentCatalogMetadata: RemoteCatalogMetadata? {
        snapshot?.agentCatalogMetadata
    }

    /// An interruption can pause sending without interrupting local editing.
    var canDraftChat: Bool {
        snapshot?.authorization.allows(.control) == true
    }

    var reducerCursor: UInt64 { reducer.cursor }

    func session(id: UUID) -> SessionRow? {
        _ = sessions
        return sessionsByID[id]
    }

    func parentByID(for workspaceID: String) -> [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for session in sessions where session.workspaceID == workspaceID {
            guard let parentID = session.parentSessionID, parentID != session.id else { continue }
            result[session.id] = parentID
        }
        return result
    }

    func chatList(for workspaceID: String) -> [RemoteChatListItem] {
        _ = projectionVersion
        if let cached = cachedChatLists[workspaceID] {
            return cached
        }
        let projected = RemoteChatListProjection.project(
            historyEntries: workspaceHistory[workspaceID]?.entries ?? [],
            sessions: sessions,
            provisionalRoutes: Array(provisionalSessionRoutes.values),
            workspaceID: workspaceID
        )
        cachedChatLists[workspaceID] = projected
        return projected
    }

    func navigationRows(
        for workspaceID: String,
        selectedSessionID: UUID?
    ) -> [RemoteSessionNavigationRow] {
        navigationProjection(
            for: workspaceID,
            selectedSessionID: selectedSessionID,
            sortOrder: .mostRecent,
            filter: .all,
            treeState: RemoteSessionTreeState(),
            searchQuery: "",
            collapseTreesByDefault: false
        ).rows
    }

    func navigationRows(
        for workspaceID: String,
        selectedSessionID: UUID?,
        sortOrder: RemoteSessionSortOrder,
        filter: RemoteSessionFilter = .all,
        expandedNodeIDs: Set<UUID> = [],
        manuallyCollapsedNodeIDs: Set<UUID> = [],
        searchQuery: String = ""
    ) -> [RemoteSessionNavigationRow] {
        navigationProjection(
            for: workspaceID,
            selectedSessionID: selectedSessionID,
            sortOrder: sortOrder,
            filter: filter,
            treeState: RemoteSessionTreeState(
                expandedNodeIDs: expandedNodeIDs,
                manuallyCollapsedNodeIDs: manuallyCollapsedNodeIDs
            ),
            searchQuery: searchQuery,
            collapseTreesByDefault: true
        ).rows
    }

    func navigationProjection(
        for workspaceID: String,
        selectedSessionID: UUID?,
        sortOrder: RemoteSessionSortOrder = .attentionFirst,
        filter: RemoteSessionFilter = .all,
        treeState: RemoteSessionTreeState = RemoteSessionTreeState(),
        searchQuery: String = "",
        collapseTreesByDefault: Bool = true
    ) -> RemoteSessionNavigationProjectionResult {
        _ = projectionVersion
        let normalizedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = NavigationProjectionCacheKey(
            workspaceID: workspaceID,
            selectedSessionID: selectedSessionID,
            sortOrder: sortOrder,
            filter: filter,
            treeState: treeState,
            searchQuery: normalizedQuery,
            collapseTreesByDefault: collapseTreesByDefault
        )
        if let cached = cachedNavigationResults[key] {
            return cached
        }
        let projected = RemoteSessionNavigationProjection.projectResult(
            items: chatList(for: workspaceID),
            sessions: snapshot?.sessions.filter { $0.workspaceID == workspaceID } ?? [],
            selectedSessionID: selectedSessionID,
            unseenBySessionID: unseenStateBySessionID,
            sortOrder: sortOrder,
            filter: filter,
            expandedNodeIDs: treeState.expandedNodeIDs,
            manuallyCollapsedNodeIDs: treeState.manuallyCollapsedNodeIDs,
            searchQuery: normalizedQuery,
            collapseTreesByDefault: collapseTreesByDefault
        )
        if cachedNavigationResults.count >= 16 {
            cachedNavigationResults.removeAll(keepingCapacity: true)
        }
        cachedNavigationResults[key] = projected
        return projected
    }

    func workspaceID(forPendingSessionID sessionID: UUID) -> String? {
        RemotePendingSessionRouteResolver.workspaceID(
            for: sessionID,
            provisionalRoutes: Array(provisionalSessionRoutes.values),
            sessions: snapshot?.sessions ?? [],
            historyEntries: workspaceHistory.values.flatMap(\.entries)
        )
    }

    func setVisibleSessionID(_ sessionID: UUID?) {
        visibleSessionID = sessionID
        if let sessionID { acknowledgeSession(sessionID) }
    }

    func acknowledgeSession(_ sessionID: UUID) {
        let updated = RemoteSessionUnseenProjection.acknowledging(
            sessionID: sessionID,
            in: unseenStateBySessionID
        )
        if unseenStateBySessionID != updated {
            unseenStateBySessionID = updated
            invalidateProjectionCaches()
        }
    }

    func markNarrativeUnread(for sessionID: UUID) {
        let updated = RemoteSessionUnseenProjection.markingNarrative(
            sessionID: sessionID,
            in: unseenStateBySessionID
        )
        if unseenStateBySessionID != updated {
            unseenStateBySessionID = updated
            invalidateProjectionCaches()
        }
    }

    func setSelectionOverride(_ selection: RemoteAgentSelection, for sessionID: UUID) {
        if selectionOverridesBySessionID[sessionID] != selection {
            selectionOverridesBySessionID[sessionID] = selection
            rebuildSessionsCache()
            invalidateProjectionCaches()
        }
    }

    func addProvisionalRoute(_ route: RemoteProvisionalSessionRoute) {
        if provisionalSessionRoutes[route.sessionID] != route {
            provisionalSessionRoutes[route.sessionID] = route
            invalidateProjectionCaches()
        }
    }

    func setPendingWorkspacePresentation(_ request: RemoteWorkspacePresentation?) {
        if pendingWorkspacePresentation != request {
            pendingWorkspacePresentation = request
        }
    }

    /// Guard against stale snapshot responses from the same epoch while ALWAYS
    /// accepting snapshots when `forceReplace` is true or when `transcriptRevisionEpoch`
    /// is nil (older Macs that cannot distinguish restarts by epoch).
    func shouldAcceptSnapshot(_ newSnapshot: RemoteSnapshot, forceReplace: Bool = false) -> Bool {
        if !forceReplace,
           let current = snapshot,
           let currentEpoch = current.transcriptRevisionEpoch,
           currentEpoch == newSnapshot.transcriptRevisionEpoch,
           newSnapshot.eventCursor < reducer.cursor
        {
            return false
        }
        return true
    }

    struct SnapshotReconciliationEffects {
        let isRevisionEpochReset: Bool
        let currentSessionIDs: Set<UUID>
        let revisionUpdates: [(sessionID: UUID, revision: UInt64, shouldTriggerHandle: Bool)]
        let visibleSessionRevisionOnEpochReset: (sessionID: UUID, revision: UInt64?)?
    }

    @discardableResult
    func applySnapshot(
        _ newSnapshot: RemoteSnapshot,
        knownTranscriptRevisions: [UUID: UInt64]
    ) -> SnapshotReconciliationEffects {
        let previousSnapshot = snapshot
        let isRevisionEpochReset = RemoteTranscriptRevisionReconciliation.isEpochReset(
            previous: previousSnapshot, current: newSnapshot
        )
        reducer.replace(with: newSnapshot)
        snapshot = newSnapshot
        lastSyncAt = .now
        let effects = reconcileSnapshot(
            previous: previousSnapshot,
            current: newSnapshot,
            revisionEpochReset: isRevisionEpochReset,
            knownTranscriptRevisions: knownTranscriptRevisions
        )
        hasEstablishedSnapshot = true
        return effects
    }

    func applyEvent(
        _ event: RemoteEvent,
        knownTranscriptRevisions: [UUID: UInt64]
    ) -> (result: RemoteSnapshotApplyResult, effects: SnapshotReconciliationEffects?) {
        let previousSnapshot = snapshot
        let result = reducer.apply(event)
        switch result {
        case .applied:
            snapshot = reducer.snapshot
            lastSyncAt = .now
            let effects = snapshot.map {
                reconcileSnapshot(
                    previous: previousSnapshot,
                    current: $0,
                    revisionEpochReset: false,
                    knownTranscriptRevisions: knownTranscriptRevisions
                )
            }
            return (.applied, effects)
        case .duplicate, .snapshotRequired:
            return (result, nil)
        }
    }

    func selectHistoryWorkspace(
        _ workspaceID: String?,
        gateway: (any RemoteGatewayTransport)?,
        onReconnectNeeded: () -> Void
    ) {
        guard selectedHistoryWorkspaceID != workspaceID else { return }
        chatListTask?.cancel()
        chatListTask = nil
        loadMoreHistoryTask?.cancel()
        loadMoreHistoryTask = nil
        selectedHistoryWorkspaceID = workspaceID
        refreshChatList(using: gateway, onReconnectNeeded: onReconnectNeeded)
    }

    func refreshChatList(
        using gateway: (any RemoteGatewayTransport)?,
        onReconnectNeeded: () -> Void
    ) {
        guard let gateway else {
            onReconnectNeeded()
            return
        }
        guard let selection = selectedHistoryWorkspaceID,
              let workspaceID = UUID(uuidString: selection)
        else { return }
        chatListTask?.cancel()
        loadMoreHistoryTask?.cancel()
        loadMoreHistoryTask = nil
        let previous = workspaceHistory[selection]
        var loading = previous ?? RemoteWorkspaceHistory()
        loading.phase = .loading
        setWorkspaceHistory(loading, for: selection)
        chatListTask = Task { [weak self, weak gateway] in
            guard let self, let gateway else { return }
            do {
                let result = try await RemoteWorkspaceHistory.loadPage(
                    workspaceID: workspaceID,
                    before: nil,
                    existing: previous,
                    fetch: gateway.history
                )
                guard !Task.isCancelled, selection == selectedHistoryWorkspaceID else { return }
                setWorkspaceHistory(result, for: selection)
            } catch {
                guard !Task.isCancelled, selection == selectedHistoryWorkspaceID else { return }
                var failed = workspaceHistory[selection] ?? loading
                failed.phase = failed.entries.isEmpty ? .failed : .loaded
                setWorkspaceHistory(failed, for: selection)
            }
        }
    }

    func loadMoreChatList(
        using gateway: (any RemoteGatewayTransport)?,
        onReconnectNeeded: () -> Void
    ) {
        guard let gateway else {
            onReconnectNeeded()
            return
        }
        guard let selection = selectedHistoryWorkspaceID,
              let workspaceID = UUID(uuidString: selection),
              let existing = workspaceHistory[selection],
              existing.phase != .loading,
              existing.hasMore,
              let cursor = existing.nextCursor
        else { return }
        loadMoreHistoryTask?.cancel()
        var loading = existing
        loading.phase = .loading
        setWorkspaceHistory(loading, for: selection)
        loadMoreHistoryTask = Task { [weak self, weak gateway] in
            guard let self, let gateway else { return }
            do {
                let result = try await RemoteWorkspaceHistory.loadPage(
                    workspaceID: workspaceID,
                    before: cursor,
                    existing: existing,
                    fetch: gateway.history
                )
                guard !Task.isCancelled, selection == selectedHistoryWorkspaceID else { return }
                setWorkspaceHistory(result, for: selection)
            } catch {
                guard !Task.isCancelled, selection == selectedHistoryWorkspaceID else { return }
                var failed = existing
                failed.phase = .failed
                setWorkspaceHistory(failed, for: selection)
            }
        }
    }

    /// Cancels in-flight history loads, transitions any `.loading` history phases out
    /// of `.loading` so offline UI does not spin forever, and returns cleared provisional IDs.
    func handleDisconnect() -> Set<UUID> {
        chatListTask?.cancel()
        chatListTask = nil
        loadMoreHistoryTask?.cancel()
        loadMoreHistoryTask = nil

        var updatedHistory = workspaceHistory
        var historyChanged = false
        for (workspaceID, var history) in updatedHistory where history.phase == .loading {
            history.phase = history.entries.isEmpty ? .failed : .loaded
            updatedHistory[workspaceID] = history
            historyChanged = true
        }
        if historyChanged {
            workspaceHistory = updatedHistory
            invalidateProjectionCaches()
        }

        let provisionalIDs = Set(provisionalSessionRoutes.keys)
        if !provisionalSessionRoutes.isEmpty {
            provisionalSessionRoutes = [:]
            invalidateProjectionCaches()
        }
        return provisionalIDs
    }

    func reset() {
        chatListTask?.cancel()
        chatListTask = nil
        loadMoreHistoryTask?.cancel()
        loadMoreHistoryTask = nil
        selectedHistoryWorkspaceID = nil
        reducer = RemoteSnapshotReducer()
        hasEstablishedSnapshot = false
        visibleSessionID = nil
        if snapshot != nil { snapshot = nil }
        if lastSyncAt != nil { lastSyncAt = nil }
        if !workspaceHistory.isEmpty { workspaceHistory = [:] }
        if !unseenStateBySessionID.isEmpty { unseenStateBySessionID = [:] }
        if !provisionalSessionRoutes.isEmpty { provisionalSessionRoutes = [:] }
        if !selectionOverridesBySessionID.isEmpty { selectionOverridesBySessionID = [:] }
        if pendingWorkspacePresentation != nil { pendingWorkspacePresentation = nil }
        if !sessions.isEmpty { sessions = [] }
        sessionsByID = [:]
        invalidateProjectionCaches()
    }

    private func reconcileSnapshot(
        previous: RemoteSnapshot?,
        current: RemoteSnapshot,
        revisionEpochReset: Bool,
        knownTranscriptRevisions: [UUID: UInt64]
    ) -> SnapshotReconciliationEffects {
        let updatedOverrides = reconcileSelectionOverrides(
            previous: previous,
            current: current,
            revisionEpochReset: revisionEpochReset
        )
        if selectionOverridesBySessionID != updatedOverrides {
            selectionOverridesBySessionID = updatedOverrides
        }

        var nextUnseen = RemoteSessionUnseenProjection.reconcileRunTransitions(
            previous: previous?.sessions ?? [],
            current: current.sessions,
            existing: unseenStateBySessionID,
            visibleSessionID: visibleSessionID,
            isInitial: !hasEstablishedSnapshot || revisionEpochReset
        )

        var nextProvisional = provisionalSessionRoutes
        var revisionUpdates: [(sessionID: UUID, revision: UInt64, shouldTriggerHandle: Bool)] = []

        for session in current.sessions {
            if nextProvisional[session.sessionID] != nil {
                nextProvisional[session.sessionID] = nil
            }
            if let revision = session.transcriptRevision {
                let known = revisionEpochReset ? nil : knownTranscriptRevisions[session.sessionID]
                if hasEstablishedSnapshot,
                   !revisionEpochReset,
                   known.map({ revision > $0 }) ?? true
                {
                    revisionUpdates.append((session.sessionID, revision, true))
                } else if known == nil || revision >= (known ?? 0) {
                    revisionUpdates.append((session.sessionID, revision, false))
                }
            }
        }

        let currentIDs = Set(current.sessions.map(\.sessionID))
        nextUnseen = nextUnseen.filter { currentIDs.contains($0.key) }

        let unseenChanged = unseenStateBySessionID != nextUnseen
        if unseenChanged {
            unseenStateBySessionID = nextUnseen
        }
        let provisionalChanged = provisionalSessionRoutes != nextProvisional
        if provisionalChanged {
            provisionalSessionRoutes = nextProvisional
        }

        let sessionsChanged = rebuildSessionsCache()
        if sessionsChanged || unseenChanged || provisionalChanged {
            invalidateProjectionCaches()
        }

        let epochResetVisible: (UUID, UInt64?)? = if revisionEpochReset, let visibleSessionID {
            (
                visibleSessionID,
                current.sessions.first(where: { $0.sessionID == visibleSessionID })?.transcriptRevision
            )
        } else {
            nil
        }

        return SnapshotReconciliationEffects(
            isRevisionEpochReset: revisionEpochReset,
            currentSessionIDs: currentIDs,
            revisionUpdates: revisionUpdates,
            visibleSessionRevisionOnEpochReset: epochResetVisible
        )
    }

    private func reconcileSelectionOverrides(
        previous: RemoteSnapshot?,
        current: RemoteSnapshot,
        revisionEpochReset: Bool
    ) -> [UUID: RemoteAgentSelection] {
        guard !selectionOverridesBySessionID.isEmpty else { return [:] }
        if revisionEpochReset { return [:] }

        let previousByID = Dictionary(
            (previous?.sessions ?? []).map { ($0.sessionID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let currentByID = Dictionary(
            current.sessions.map { ($0.sessionID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )

        return selectionOverridesBySessionID.filter { sessionID, override in
            let previousSession = previousByID[sessionID]
            guard let authoritative = currentByID[sessionID] else {
                // Prune overrides for sessions that were removed from the snapshot,
                // while retaining overrides for saved chats not currently in `snapshot.sessions`.
                return previousSession == nil
            }
            // Clear once the Mac's snapshot reflects our override.
            let matchesOverride = authoritative.agent == override.agentID
                && authoritative.model == override.modelID
                && authoritative.reasoningEffort == override.reasoningEffort
            if matchesOverride { return false }

            // Clear if the Mac changed the session's selection since the previous snapshot
            // so a phone-side override never permanently masks a Mac-side model change.
            if let previousSession {
                let macChangedSelection = previousSession.agent != authoritative.agent
                    || previousSession.model != authoritative.model
                    || previousSession.reasoningEffort != authoritative.reasoningEffort
                if macChangedSelection { return false }
            }
            return true
        }
    }

    private func setWorkspaceHistory(_ history: RemoteWorkspaceHistory, for workspaceID: String) {
        guard workspaceHistory[workspaceID] != history else { return }
        workspaceHistory[workspaceID] = history
        invalidateProjectionCaches()
    }

    @discardableResult
    private func rebuildSessionsCache() -> Bool {
        let nextSessions = snapshot?.sessions.map {
            SessionRow($0, selectionOverride: selectionOverridesBySessionID[$0.sessionID])
        } ?? []
        guard sessions != nextSessions else { return false }
        sessions = nextSessions
        sessionsByID = Dictionary(
            nextSessions.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        return true
    }

    private func invalidateProjectionCaches() {
        cachedChatLists.removeAll(keepingCapacity: true)
        cachedNavigationResults.removeAll(keepingCapacity: true)
        projectionVersion &+= 1
    }
}

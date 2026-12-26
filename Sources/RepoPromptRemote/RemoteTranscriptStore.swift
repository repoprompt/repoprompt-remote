import Foundation
import Observation
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol

@MainActor @Observable
final class RemoteTranscriptStore {
    private struct TaskSlot {
        let token: UUID
        let task: Task<Void, Never>
    }

    private(set) var transcriptTimelinesBySessionID: [UUID: RemoteTranscriptTimelineState] = [:]
    private(set) var transcriptDetailStates: [UUID: RemoteAppModel.TranscriptDetailState] = [:]

    @ObservationIgnored private var transcriptInitialTasks: [UUID: TaskSlot] = [:]
    @ObservationIgnored private var transcriptLatestTasks: [UUID: TaskSlot] = [:]
    @ObservationIgnored private var transcriptOlderTasks: [UUID: TaskSlot] = [:]
    @ObservationIgnored private var transcriptDetailTasks: [UUID: TaskSlot] = [:]
    @ObservationIgnored private var olderPageWaiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private(set) var knownTranscriptRevisions: [UUID: UInt64] = [:]
    @ObservationIgnored private var warmPrefetchedSessionIDs: Set<UUID> = []
    @ObservationIgnored private var timelineAccessOrder: [UUID] = []
    @ObservationIgnored private let maxCachedTimelines: Int

    init(maxCachedTimelines: Int = 16) {
        self.maxCachedTimelines = max(1, maxCachedTimelines)
    }

    deinit {
        transcriptInitialTasks.values.forEach { $0.task.cancel() }
        transcriptLatestTasks.values.forEach { $0.task.cancel() }
        transcriptOlderTasks.values.forEach { $0.task.cancel() }
        transcriptDetailTasks.values.forEach { $0.task.cancel() }
        olderPageWaiters.values.forEach { waiters in
            waiters.values.forEach { $0.resume() }
        }
    }

    var transcriptItemsBySessionID: [UUID: [RemoteTranscriptItem]] {
        transcriptTimelinesBySessionID.mapValues(\.orderedItems)
    }

    func transcriptItems(for sessionID: UUID) -> [RemoteTranscriptItem] {
        transcriptTimelinesBySessionID[sessionID]?.orderedItems ?? []
    }

    func transcriptItems(for sessionID: String) -> [RemoteTranscriptItem] {
        guard let uuid = UUID(uuidString: sessionID) else { return [] }
        return transcriptItems(for: uuid)
    }

    func presentationElements(for sessionID: UUID) -> [RemoteTranscriptPresentationElement] {
        transcriptTimelinesBySessionID[sessionID]?.presentationElements ?? []
    }

    func timeline(for sessionID: UUID) -> RemoteTranscriptTimelineState? {
        transcriptTimelinesBySessionID[sessionID]
    }

    func transcriptHasMore(for sessionID: UUID) -> Bool {
        transcriptTimelinesBySessionID[sessionID]?.hasOlder == true
    }

    func hasCompletedWarmPrefetch(for sessionID: UUID) -> Bool {
        warmPrefetchedSessionIDs.contains(sessionID)
    }

    func markWarmPrefetchCompleted(for sessionID: UUID) {
        warmPrefetchedSessionIDs.insert(sessionID)
    }

    func hasActiveTask(for sessionID: UUID, kind: RemoteTranscriptLoadKind) -> Bool {
        switch kind {
        case .initial: transcriptInitialTasks[sessionID] != nil
        case .latest: transcriptLatestTasks[sessionID] != nil
        case .older: transcriptOlderTasks[sessionID] != nil
        }
    }

    func touch(sessionID: UUID) {
        timelineAccessOrder.removeAll { $0 == sessionID }
        timelineAccessOrder.append(sessionID)
    }

    func recordKnownRevision(_ revision: UInt64, for sessionID: UUID) {
        knownTranscriptRevisions[sessionID] = max(knownTranscriptRevisions[sessionID] ?? 0, revision)
    }

    func pruneKnownRevisions(keeping sessionIDs: Set<UUID>) {
        knownTranscriptRevisions = knownTranscriptRevisions.filter { sessionIDs.contains($0.key) }
    }

    func resetRevisionEpochs() {
        knownTranscriptRevisions = [:]
        for sessionID in Array(transcriptTimelinesBySessionID.keys) {
            var timeline = transcriptTimelinesBySessionID[sessionID] ?? RemoteTranscriptTimelineState()
            timeline.resetRevisionEpoch()
            setTimeline(timeline, for: sessionID)
        }
    }

    func handleTranscriptRevision(
        sessionID: UUID,
        revision: UInt64,
        isVisible: Bool,
        gateway: (any RemoteGatewayTransport)?,
        visibleSessionID: UUID?,
        onAcknowledge: (UUID) -> Void,
        onMarkUnread: (UUID) -> Void,
        onError: @escaping (String) -> Void
    ) {
        let disposition = RemoteTranscriptRevisionReconciliation.disposition(
            incomingRevision: revision,
            knownRevision: knownTranscriptRevisions[sessionID],
            loadedRevision: transcriptTimelinesBySessionID[sessionID]?.loadedRevision,
            isVisible: isVisible
        )
        switch disposition {
        case .ignore:
            return
        case .recordOnly:
            recordKnownRevision(revision, for: sessionID)
        case .refreshLatest:
            // Do NOT advance `knownTranscriptRevisions[sessionID]` until `refreshLatestTranscript`
            // succeeds so failed or cancelled refreshes retry on the next snapshot/event.
            onAcknowledge(sessionID)
            refreshLatestTranscript(
                for: sessionID,
                revision: revision,
                gateway: gateway,
                visibleSessionID: visibleSessionID,
                onError: onError
            )
        case .markUnread:
            recordKnownRevision(revision, for: sessionID)
            onMarkUnread(sessionID)
        }
    }

    func loadTranscript(
        for sessionID: UUID,
        gateway: (any RemoteGatewayTransport)?,
        visibleSessionID: UUID?,
        onAcknowledge: (UUID) -> Void,
        onReconnectNeeded: () -> Void,
        onError: @escaping (String) -> Void
    ) {
        guard let gateway else {
            onReconnectNeeded()
            return
        }
        onAcknowledge(sessionID)
        cancelAllMutationTasks(for: sessionID)
        touch(sessionID: sessionID)
        let generation = beginTranscriptLoad(.initial, for: sessionID)
        let token = UUID()
        let task = Task { [weak self, weak gateway] in
            guard let self else { return }
            defer {
                if self.transcriptInitialTasks[sessionID]?.token == token {
                    self.transcriptInitialTasks[sessionID] = nil
                }
            }
            guard let gateway else { return }
            do {
                let page = try await gateway.recentTranscript(sessionID: sessionID)
                guard !Task.isCancelled else { return }
                applyTranscriptPage(
                    page,
                    kind: .initial,
                    generation: generation,
                    for: sessionID,
                    visibleSessionID: visibleSessionID
                )
            } catch {
                guard !RemoteErrorClassification.isExpectedCancellation(error) else { return }
                failTranscriptLoad(error, kind: .initial, generation: generation, for: sessionID, onError: onError)
            }
        }
        transcriptInitialTasks[sessionID] = TaskSlot(token: token, task: task)
    }

    func loadMoreTranscript(
        for sessionID: UUID,
        gateway: (any RemoteGatewayTransport)?,
        visibleSessionID: UUID?,
        onError: @escaping (String) -> Void,
        onCompletion: ((Bool) -> Void)? = nil
    ) {
        guard let timeline = transcriptTimelinesBySessionID[sessionID], timeline.hasOlder else {
            onCompletion?(false)
            return
        }
        let usesLegacyPaging = timeline.isLegacyPaging
        let legacyAfter = timeline.legacyNextSequenceIndex
        let recentCursor = timeline.olderCursor

        // Validate cursor BEFORE transitioning `olderPageState` to `.loading` so it
        // can never get stuck in `.loading` on an early return.
        if usesLegacyPaging {
            guard legacyAfter != nil else {
                onCompletion?(false)
                return
            }
        } else {
            guard recentCursor != nil else {
                onCompletion?(false)
                return
            }
        }

        // Cancel only a prior `.older` fetch — keep live `.latest` refreshes running.
        transcriptOlderTasks[sessionID]?.task.cancel()
        transcriptOlderTasks[sessionID] = nil
        resumeAllOlderPageWaiters(for: sessionID)
        touch(sessionID: sessionID)
        let generation = beginTranscriptLoad(.older, for: sessionID)
        let token = UUID()
        let task = Task { [weak self, weak gateway] in
            guard let self else {
                onCompletion?(false)
                return
            }
            var succeeded = false
            defer {
                if self.transcriptOlderTasks[sessionID]?.token == token {
                    self.transcriptOlderTasks[sessionID] = nil
                    self.resumeAllOlderPageWaiters(for: sessionID)
                }
                onCompletion?(succeeded)
            }
            do {
                guard let gateway else { throw RemotePairingError.unavailableDesktop }
                let page: RemoteTranscriptPage
                if usesLegacyPaging, let legacyAfter {
                    page = try await gateway.transcript(
                        sessionID: sessionID,
                        afterSequenceIndex: legacyAfter
                    )
                } else if let recentCursor {
                    page = try await gateway.recentTranscript(
                        sessionID: sessionID,
                        before: recentCursor
                    )
                } else {
                    return
                }
                guard !Task.isCancelled else { return }
                applyTranscriptPage(
                    page,
                    kind: .older,
                    generation: generation,
                    for: sessionID,
                    visibleSessionID: visibleSessionID
                )
                succeeded = true
            } catch {
                guard !RemoteErrorClassification.isExpectedCancellation(error) else { return }
                failTranscriptLoad(error, kind: .older, generation: generation, for: sessionID, onError: onError)
            }
        }
        transcriptOlderTasks[sessionID] = TaskSlot(token: token, task: task)
    }

    /// Suspends until the currently active `.older` page load for `sessionID` finishes,
    /// returning immediately if no load is active or if the calling task is cancelled.
    func waitForActiveOlderPageLoad(for sessionID: UUID) async {
        guard transcriptOlderTasks[sessionID] != nil, !Task.isCancelled else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard transcriptOlderTasks[sessionID] != nil, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                olderPageWaiters[sessionID, default: [:]][waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeOlderPageWaiter(sessionID: sessionID, waiterID: waiterID)
            }
        }
    }

    func refreshLatestTranscript(
        for sessionID: UUID,
        revision: UInt64?,
        gateway: (any RemoteGatewayTransport)?,
        visibleSessionID: UUID?,
        onError: @escaping (String) -> Void
    ) {
        if let revision,
           let loaded = transcriptTimelinesBySessionID[sessionID]?.loadedRevision,
           revision <= loaded
        {
            recordKnownRevision(revision, for: sessionID)
            return
        }
        // Cancel only head-track tasks (`.initial` / `.latest`) so live streaming never
        // aborts an in-flight "Load earlier" (`.older`) request.
        transcriptInitialTasks[sessionID]?.task.cancel()
        transcriptLatestTasks[sessionID]?.task.cancel()
        transcriptInitialTasks[sessionID] = nil
        transcriptLatestTasks[sessionID] = nil

        let existingTimeline = transcriptTimelinesBySessionID[sessionID]
        let startsInLegacyMode = existingTimeline?.isLegacyPaging == true
        let legacyStart = existingTimeline?.legacyRefreshSequenceIndex
        touch(sessionID: sessionID)
        let generation = beginTranscriptLoad(.latest, for: sessionID)
        let token = UUID()
        let task = Task { [weak self, weak gateway] in
            guard let self else { return }
            defer {
                if self.transcriptLatestTasks[sessionID]?.token == token {
                    self.transcriptLatestTasks[sessionID] = nil
                }
            }
            do {
                guard let gateway else { throw RemotePairingError.unavailableDesktop }
                if startsInLegacyMode {
                    guard let legacyStart else { throw RemoteGatewayError.invalidResponse }
                    try await refreshLegacyTranscript(
                        gateway: gateway,
                        sessionID: sessionID,
                        startingAfter: legacyStart,
                        initialPage: nil,
                        generation: generation,
                        requestedRevision: revision,
                        visibleSessionID: visibleSessionID
                    )
                    return
                }

                var page = try await gateway.recentTranscript(sessionID: sessionID)
                try Task.checkCancellation()
                guard page.pagingMode == .recentBackward else {
                    try await refreshLegacyTranscript(
                        gateway: gateway,
                        sessionID: sessionID,
                        startingAfter: page.nextSequenceIndex,
                        initialPage: page,
                        generation: generation,
                        requestedRevision: revision,
                        visibleSessionID: visibleSessionID
                    )
                    return
                }

                var batch = RemoteTranscriptRecentRefreshBatch(
                    existingItems: existingTimeline?.orderedItems ?? []
                )
                var visitedCursors: Set<RemoteTranscriptCursor> = []
                while true {
                    try Task.checkCancellation()
                    if batch.append(page) {
                        let completePage = try batch.combinedPage(requestedRevision: revision)
                        applyTranscriptPage(
                            completePage,
                            kind: .latest,
                            generation: generation,
                            requestedRevision: revision,
                            for: sessionID,
                            visibleSessionID: visibleSessionID
                        )
                        return
                    }
                    guard let before = batch.nextOlderCursor,
                          visitedCursors.insert(before).inserted
                    else { throw RemoteGatewayError.invalidResponse }
                    page = try await gateway.recentTranscript(
                        sessionID: sessionID,
                        before: before
                    )
                    guard page.pagingMode == .recentBackward else {
                        throw RemoteGatewayError.invalidResponse
                    }
                }
            } catch {
                guard !RemoteErrorClassification.isExpectedCancellation(error) else { return }
                failTranscriptLoad(error, kind: .latest, generation: generation, for: sessionID, onError: onError)
            }
        }
        transcriptLatestTasks[sessionID] = TaskSlot(token: token, task: task)
    }

    func loadTranscriptDetails(
        for sessionID: UUID,
        itemID: UUID,
        gateway: (any RemoteGatewayTransport)?,
        onClearTransientError: () -> Void
    ) {
        onClearTransientError()
        transcriptDetailTasks[itemID]?.task.cancel()
        setDetailState(.loading, for: itemID)
        let token = UUID()
        let task = Task { [weak self, weak gateway] in
            guard let self else { return }
            defer {
                if self.transcriptDetailTasks[itemID]?.token == token {
                    self.transcriptDetailTasks[itemID] = nil
                }
            }
            do {
                guard let gateway else { throw RemotePairingError.unavailableDesktop }
                let item = transcriptTimelinesBySessionID[sessionID]?.itemsByID[itemID]
                var page = try await gateway.transcript(
                    sessionID: sessionID,
                    itemID: itemID,
                    limit: 1,
                    includeDetails: true
                )
                if !page.items.contains(where: { $0.id == itemID }), let item {
                    // Older CE builds ignore `item_id`; use the actual legacy
                    // `> after` contract and fetch enough tied rows to match.
                    page = try await gateway.transcript(
                        sessionID: sessionID,
                        afterSequenceIndex: item.sequenceIndex - 1,
                        limit: 200,
                        includeDetails: true
                    )
                }
                guard let detailedItem = page.items.first(where: { $0.id == itemID }) else {
                    throw RemoteGatewayError.requestRejected(
                        RemoteErrorResponse(
                            code: "transcript_item_not_found",
                            message: "That transcript detail is no longer available. Try refreshing and retrying.",
                            retryable: true
                        )
                    )
                }
                try Task.checkCancellation()
                guard self.transcriptDetailTasks[itemID]?.token == token else { return }
                var timeline = transcriptTimelinesBySessionID[sessionID] ?? RemoteTranscriptTimelineState()
                timeline.mergeDetails(from: detailedItem)
                setTimeline(timeline, for: sessionID)
                setDetailState(.loaded, for: itemID)
            } catch {
                guard !RemoteErrorClassification.isExpectedCancellation(error), !Task.isCancelled else { return }
                guard self.transcriptDetailTasks[itemID]?.token == token else { return }
                setDetailState(.failed, for: itemID)
            }
        }
        transcriptDetailTasks[itemID] = TaskSlot(token: token, task: task)
    }

    func cancelAllTasks() {
        transcriptInitialTasks.values.forEach { $0.task.cancel() }
        transcriptLatestTasks.values.forEach { $0.task.cancel() }
        transcriptOlderTasks.values.forEach { $0.task.cancel() }
        transcriptDetailTasks.values.forEach { $0.task.cancel() }
        transcriptInitialTasks = [:]
        transcriptLatestTasks = [:]
        transcriptOlderTasks = [:]
        transcriptDetailTasks = [:]
        resumeAllOlderPageWaiters()
        if !transcriptDetailStates.isEmpty { transcriptDetailStates = [:] }
        for sessionID in Array(transcriptTimelinesBySessionID.keys) {
            guard var timeline = transcriptTimelinesBySessionID[sessionID] else { continue }
            timeline.cancelInFlightLoads()
            setTimeline(timeline, for: sessionID)
        }
    }

    func reset() {
        cancelAllTasks()
        if !transcriptTimelinesBySessionID.isEmpty { transcriptTimelinesBySessionID = [:] }
        knownTranscriptRevisions = [:]
        warmPrefetchedSessionIDs = []
        timelineAccessOrder = []
    }

    private func refreshLegacyTranscript(
        gateway: any RemoteGatewayTransport,
        sessionID: UUID,
        startingAfter: Int?,
        initialPage: RemoteTranscriptPage?,
        generation: UInt64,
        requestedRevision: UInt64?,
        visibleSessionID: UUID?
    ) async throws {
        var fetchedByID: [UUID: RemoteTranscriptItem] = [:]
        var lastPage = initialPage
        initialPage?.items.forEach { fetchedByID[$0.id] = $0 }
        var after: Int? = if let initialPage {
            initialPage.hasMore ? initialPage.nextSequenceIndex : nil
        } else {
            startingAfter
        }
        var visitedCursors: Set<Int> = []
        if initialPage?.hasMore == true, after == nil {
            throw RemoteGatewayError.invalidResponse
        }

        while let cursor = after {
            guard visitedCursors.insert(cursor).inserted else {
                throw RemoteGatewayError.invalidResponse
            }
            try Task.checkCancellation()
            let page = try await gateway.transcript(
                sessionID: sessionID,
                afterSequenceIndex: cursor
            )
            try Task.checkCancellation()
            page.items.forEach { fetchedByID[$0.id] = $0 }
            lastPage = page
            if page.hasMore {
                guard let next = page.nextSequenceIndex, next != cursor else {
                    throw RemoteGatewayError.invalidResponse
                }
                after = next
            } else {
                after = nil
            }
        }

        guard let lastPage else { throw RemoteGatewayError.invalidResponse }
        let completePage = RemoteTranscriptPage(
            sessionID: sessionID,
            items: Array(fetchedByID.values),
            hasMore: false,
            eventCursor: lastPage.eventCursor,
            transcriptRevision: lastPage.transcriptRevision ?? requestedRevision,
            transcriptRevisionEpoch: lastPage.transcriptRevisionEpoch,
            chatConfiguration: lastPage.chatConfiguration
        )
        applyTranscriptPage(
            completePage,
            kind: .latest,
            generation: generation,
            requestedRevision: requestedRevision,
            for: sessionID,
            visibleSessionID: visibleSessionID
        )
    }

    private func beginTranscriptLoad(
        _ kind: RemoteTranscriptLoadKind,
        for sessionID: UUID
    ) -> UInt64 {
        var timeline = transcriptTimelinesBySessionID[sessionID] ?? RemoteTranscriptTimelineState()
        let generation = timeline.begin(kind)
        setTimeline(timeline, for: sessionID)
        return generation
    }

    func applyTranscriptPage(
        _ page: RemoteTranscriptPage,
        kind: RemoteTranscriptLoadKind,
        generation: UInt64,
        requestedRevision: UInt64? = nil,
        for sessionID: UUID,
        visibleSessionID: UUID?
    ) {
        var timeline = transcriptTimelinesBySessionID[sessionID] ?? RemoteTranscriptTimelineState()
        let result = timeline.applyCapturingInvalidatedDetails(
            page,
            kind: kind,
            generation: generation,
            requestedRevision: requestedRevision
        )
        guard result.applied else { return }
        setTimeline(timeline, for: sessionID)
        if !result.invalidatedDetailIDs.isEmpty {
            invalidateDetailStates(for: result.invalidatedDetailIDs)
        }
        if kind == .older {
            warmPrefetchedSessionIDs.insert(sessionID)
        } else if let loadedRevision = timeline.loadedRevision {
            recordKnownRevision(loadedRevision, for: sessionID)
        }
        touch(sessionID: sessionID)
        evictInactiveTimelinesIfNeeded(preserving: visibleSessionID)
    }

    private func failTranscriptLoad(
        _ error: Error,
        kind: RemoteTranscriptLoadKind,
        generation: UInt64,
        for sessionID: UUID,
        onError: (String) -> Void
    ) {
        var timeline = transcriptTimelinesBySessionID[sessionID] ?? RemoteTranscriptTimelineState()
        guard timeline.fail(error.localizedDescription, kind: kind, generation: generation) else { return }
        if kind == .older {
            warmPrefetchedSessionIDs.remove(sessionID)
        }
        setTimeline(timeline, for: sessionID)
        onError("Transcript unavailable: \(error.localizedDescription)")
    }

    private func invalidateDetailStates(for itemIDs: Set<UUID>) {
        var updated = transcriptDetailStates
        var changed = false
        for itemID in itemIDs {
            transcriptDetailTasks[itemID]?.task.cancel()
            transcriptDetailTasks[itemID] = nil
            if updated.removeValue(forKey: itemID) != nil {
                changed = true
            }
        }
        if changed {
            transcriptDetailStates = updated
        }
    }

    private func evictInactiveTimelinesIfNeeded(preserving visibleSessionID: UUID?) {
        guard transcriptTimelinesBySessionID.count > maxCachedTimelines else { return }
        var evictedItemIDs: Set<UUID> = []
        var idx = 0
        while transcriptTimelinesBySessionID.count > maxCachedTimelines, idx < timelineAccessOrder.count {
            let candidate = timelineAccessOrder[idx]
            let isActive = candidate == visibleSessionID
                || transcriptInitialTasks[candidate] != nil
                || transcriptLatestTasks[candidate] != nil
                || transcriptOlderTasks[candidate] != nil
            if isActive {
                idx += 1
                continue
            }
            timelineAccessOrder.remove(at: idx)
            warmPrefetchedSessionIDs.remove(candidate)
            if let removed = transcriptTimelinesBySessionID.removeValue(forKey: candidate) {
                evictedItemIDs.formUnion(removed.itemsByID.keys)
            }
        }
        if !evictedItemIDs.isEmpty {
            invalidateDetailStates(for: evictedItemIDs)
        }
    }

    private func cancelAllMutationTasks(for sessionID: UUID) {
        transcriptInitialTasks[sessionID]?.task.cancel()
        transcriptLatestTasks[sessionID]?.task.cancel()
        transcriptOlderTasks[sessionID]?.task.cancel()
        transcriptInitialTasks[sessionID] = nil
        transcriptLatestTasks[sessionID] = nil
        transcriptOlderTasks[sessionID] = nil
        resumeAllOlderPageWaiters(for: sessionID)
    }

    private func resumeOlderPageWaiter(sessionID: UUID, waiterID: UUID) {
        guard let continuation = olderPageWaiters[sessionID]?.removeValue(forKey: waiterID) else { return }
        if olderPageWaiters[sessionID]?.isEmpty == true {
            olderPageWaiters.removeValue(forKey: sessionID)
        }
        continuation.resume()
    }

    private func resumeAllOlderPageWaiters(for sessionID: UUID) {
        guard let waiters = olderPageWaiters.removeValue(forKey: sessionID) else { return }
        waiters.values.forEach { $0.resume() }
    }

    private func resumeAllOlderPageWaiters() {
        let allWaiters = olderPageWaiters
        olderPageWaiters = [:]
        for waiters in allWaiters.values {
            waiters.values.forEach { $0.resume() }
        }
    }

    private func setTimeline(_ timeline: RemoteTranscriptTimelineState, for sessionID: UUID) {
        if transcriptTimelinesBySessionID[sessionID] != timeline {
            transcriptTimelinesBySessionID[sessionID] = timeline
        }
    }

    private func setDetailState(_ state: RemoteAppModel.TranscriptDetailState?, for itemID: UUID) {
        if transcriptDetailStates[itemID] != state {
            transcriptDetailStates[itemID] = state
        }
    }
}

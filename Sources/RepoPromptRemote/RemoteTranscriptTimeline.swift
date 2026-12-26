import RepoPromptRemoteNetworking
import Foundation
import RepoPromptRemoteProtocol

enum RemoteTranscriptLoadState: Equatable {
    case idle
    case loading
    case failed(String)
}

enum RemoteTranscriptLoadKind {
    case initial
    case latest
    case older
}

enum RemoteTranscriptPresentationState: Equatable {
    case messages
    case loading
    case waitingForMac
    case reconnect
    case failed(String)
    case empty
}

/// Per-session transcript state. The value owns ordering, identity-based merges,
/// paging metadata, revision state, cached presentation elements, and separate
/// head/older generation guards; networking remains in `RemoteTranscriptStore`.
struct RemoteTranscriptTimelineState: Equatable {
    private(set) var orderedItems: [RemoteTranscriptItem] = []
    private(set) var presentationElements: [RemoteTranscriptPresentationElement] = []
    private(set) var itemsByID: [UUID: RemoteTranscriptItem] = [:]
    private(set) var olderCursor: RemoteTranscriptCursor?
    private(set) var hasOlder = false
    private(set) var pagingMode: RemoteTranscriptPagingMode?
    private(set) var loadedRevision: UInt64?
    private(set) var loadedRevisionEpoch: UUID?
    private(set) var chatConfiguration: RemoteChatConfiguration?
    private(set) var hasLoadedTranscript = false
    private(set) var initialLoadState: RemoteTranscriptLoadState = .idle
    private(set) var latestRefreshState: RemoteTranscriptLoadState = .idle
    private(set) var olderPageState: RemoteTranscriptLoadState = .idle
    private(set) var legacyNextSequenceIndex: Int?

    /// Separate generation tracks keep live `.latest` refreshes and backward
    /// `.older` paging from cancelling or invalidating each other, while a full
    /// `.initial` load invalidates both tracks.
    private var headGeneration: UInt64 = 0
    private var olderGeneration: UInt64 = 0

    var isLegacyPaging: Bool {
        pagingMode == .legacyForward
    }

    /// CE's legacy contract returns rows with `sequenceIndex > after`, so the
    /// maximum loaded sequence itself is the resume cursor (not max + 1).
    var legacyRefreshSequenceIndex: Int? {
        legacyNextSequenceIndex ?? orderedItems.map(\.sequenceIndex).max()
    }

    var latestCursor: RemoteTranscriptCursor? {
        orderedItems.last.map(Self.cursor(for:))
    }

    func presentationState(isConnected: Bool, isRecovering: Bool) -> RemoteTranscriptPresentationState {
        if !orderedItems.isEmpty { return .messages }
        if !isConnected { return isRecovering ? .waitingForMac : .reconnect }
        if initialLoadState == .loading || latestRefreshState == .loading { return .loading }
        if case let .failed(message) = initialLoadState { return .failed(message) }
        if case let .failed(message) = latestRefreshState { return .failed(message) }
        return hasLoadedTranscript ? .empty : .loading
    }

    mutating func begin(_ kind: RemoteTranscriptLoadKind) -> UInt64 {
        switch kind {
        case .initial:
            headGeneration &+= 1
            olderGeneration &+= 1
            initialLoadState = .loading
            latestRefreshState = .idle
            olderPageState = .idle
            return headGeneration
        case .latest:
            headGeneration &+= 1
            initialLoadState = .idle
            latestRefreshState = .loading
            return headGeneration
        case .older:
            olderGeneration &+= 1
            olderPageState = .loading
            return olderGeneration
        }
    }

    @discardableResult
    mutating func apply(
        _ page: RemoteTranscriptPage,
        kind: RemoteTranscriptLoadKind,
        generation: UInt64,
        requestedRevision: UInt64? = nil
    ) -> Bool {
        applyCapturingInvalidatedDetails(
            page,
            kind: kind,
            generation: generation,
            requestedRevision: requestedRevision
        ).applied
    }

    mutating func applyCapturingInvalidatedDetails(
        _ page: RemoteTranscriptPage,
        kind: RemoteTranscriptLoadKind,
        generation: UInt64,
        requestedRevision: UInt64? = nil
    ) -> (applied: Bool, invalidatedDetailIDs: Set<UUID>) {
        guard generationIsCurrent(generation, for: kind) else { return (false, []) }

        if kind != .older {
            hasLoadedTranscript = true
            if let configuration = page.chatConfiguration { chatConfiguration = configuration }
        }
        let pageMode = page.pagingMode ?? .legacyForward
        let sortedPageItems = Self.sorted(page.items)
        let hadItems = !orderedItems.isEmpty
        var invalidatedDetailIDs: Set<UUID> = []

        switch kind {
        case .initial:
            if hadItems {
                let overlapsExisting = sortedPageItems.contains { itemsByID[$0.id] != nil }
                if overlapsExisting {
                    // Re-entering a transcript or reconnecting fetched a recent page
                    // that overlaps existing items. Merge so loaded older rows and
                    // their paging boundary remain stable.
                    invalidatedDetailIDs = merge(sortedPageItems)
                    if pagingMode == nil { pagingMode = pageMode }
                } else {
                    // No overlap (e.g. >100 items arrived while away): replace stale
                    // items instead of merging across an unbridgeable gap so paging
                    // upward via `beforeCursor` naturally fetches intermediate items.
                    invalidatedDetailIDs = Set(itemsByID.keys)
                    itemsByID = sortedPageItems.reduce(into: [:]) { $0[$1.id] = $1 }
                    pagingMode = pageMode
                    updatePagingMetadata(from: page, mode: pageMode)
                }
            } else {
                itemsByID = sortedPageItems.reduce(into: [:]) { $0[$1.id] = $1 }
                pagingMode = pageMode
                updatePagingMetadata(from: page, mode: pageMode)
            }
            initialLoadState = .idle
        case .latest:
            invalidatedDetailIDs = merge(sortedPageItems)
            if !hadItems {
                pagingMode = pageMode
                updatePagingMetadata(from: page, mode: pageMode)
            } else if pagingMode == .legacyForward, pageMode == .legacyForward {
                updatePagingMetadata(from: page, mode: pageMode)
            } else if pagingMode == nil {
                pagingMode = pageMode
            }
            latestRefreshState = .idle
        case .older:
            invalidatedDetailIDs = merge(sortedPageItems)
            pagingMode = pageMode
            updatePagingMetadata(from: page, mode: pageMode)
            olderPageState = .idle
        }

        rebuildOrderedItems()
        if let pageEpoch = page.transcriptRevisionEpoch {
            if let loadedRevisionEpoch, loadedRevisionEpoch != pageEpoch {
                loadedRevision = nil
            }
            loadedRevisionEpoch = pageEpoch
        }
        if let revision = page.transcriptRevision ?? requestedRevision {
            loadedRevision = max(loadedRevision ?? 0, revision)
        }
        return (true, invalidatedDetailIDs)
    }

    @discardableResult
    mutating func fail(
        _ message: String,
        kind: RemoteTranscriptLoadKind,
        generation: UInt64
    ) -> Bool {
        guard generationIsCurrent(generation, for: kind) else { return false }
        switch kind {
        case .initial: initialLoadState = .failed(message)
        case .latest: latestRefreshState = .failed(message)
        case .older: olderPageState = .failed(message)
        }
        return true
    }

    mutating func mergeDetails(from detailedItem: RemoteTranscriptItem, resort: Bool = true) {
        guard let current = itemsByID[detailedItem.id] else { return }
        itemsByID[detailedItem.id] = RemoteTranscriptItem(
            id: current.id,
            turnID: current.turnID,
            timestamp: current.timestamp,
            sequenceIndex: current.sequenceIndex,
            kind: current.kind,
            semanticKind: current.semanticKind,
            role: current.role,
            text: current.text,
            toolName: current.toolName,
            toolStatus: current.toolStatus,
            summaryOnly: current.summaryOnly,
            detailAvailable: detailedItem.detailAvailable,
            detailText: detailedItem.detailText,
            detail: detailedItem.detail,
            attachments: detailedItem.attachments ?? current.attachments,
            diffSummary: current.diffSummary ?? detailedItem.diffSummary
        )
        if resort { rebuildOrderedItems() }
    }

    mutating func cancelInFlightLoads() {
        if initialLoadState == .loading {
            initialLoadState = .idle
            headGeneration &+= 1
        }
        if latestRefreshState == .loading {
            latestRefreshState = .idle
            headGeneration &+= 1
        }
        if olderPageState == .loading {
            olderPageState = .idle
            olderGeneration &+= 1
        }
    }

    mutating func resetRevisionEpoch() {
        loadedRevision = nil
        loadedRevisionEpoch = nil
        chatConfiguration = nil
    }

    private mutating func rebuildOrderedItems() {
        orderedItems = Self.sorted(Array(itemsByID.values))
        presentationElements = RemoteTranscriptPresentation.elements(from: orderedItems)
    }

    private mutating func merge(_ items: [RemoteTranscriptItem]) -> Set<UUID> {
        var invalidated: Set<UUID> = []
        for item in items {
            if let cached = itemsByID[item.id] {
                let unchanged = cached.text == item.text
                    && cached.toolStatus == item.toolStatus
                    && cached.detailAvailable == item.detailAvailable
                    && cached.diffSummary == item.diffSummary
                    && cached.attachments?.map(\.id) == item.attachments?.map(\.id)
                if unchanged, cached.detail != nil || cached.detailText != nil {
                    itemsByID[item.id] = item
                    mergeDetails(from: cached, resort: false)
                } else {
                    itemsByID[item.id] = item
                    if !unchanged, item.detail == nil, item.detailText == nil {
                        invalidated.insert(item.id)
                    }
                }
            } else {
                itemsByID[item.id] = item
            }
        }
        return invalidated
    }

    private mutating func updatePagingMetadata(
        from page: RemoteTranscriptPage,
        mode: RemoteTranscriptPagingMode
    ) {
        switch mode {
        case .recentBackward:
            olderCursor = page.olderCursor
            hasOlder = page.hasOlder ?? false
            legacyNextSequenceIndex = nil
        case .legacyForward:
            olderCursor = nil
            hasOlder = page.hasMore
            legacyNextSequenceIndex = page.nextSequenceIndex
        }
    }

    private func generationIsCurrent(
        _ generation: UInt64,
        for kind: RemoteTranscriptLoadKind
    ) -> Bool {
        switch kind {
        case .initial, .latest:
            generation == headGeneration
        case .older:
            generation == olderGeneration
        }
    }

    private static func cursor(for item: RemoteTranscriptItem) -> RemoteTranscriptCursor {
        RemoteTranscriptCursor(
            sequenceIndex: item.sequenceIndex,
            timestamp: item.timestamp,
            itemID: item.id
        )
    }

    private static func sorted(_ items: [RemoteTranscriptItem]) -> [RemoteTranscriptItem] {
        items.sorted { cursor(for: $0) < cursor(for: $1) }
    }
}

/// Collects a newest-to-older refresh without mutating the visible timeline.
/// The batch becomes applicable only after it overlaps the existing tail or
/// reaches the beginning of the authoritative transcript.
struct RemoteTranscriptRecentRefreshBatch {
    private let existingItemIDs: Set<UUID>
    private let existingTail: RemoteTranscriptCursor?
    private var fetchedByID: [UUID: RemoteTranscriptItem] = [:]
    private var newestPage: RemoteTranscriptPage?
    private var lastPage: RemoteTranscriptPage?

    init(existingItems: [RemoteTranscriptItem]) {
        existingItemIDs = Set(existingItems.map(\.id))
        existingTail = existingItems.last.map(Self.cursor(for:))
    }

    mutating func append(_ page: RemoteTranscriptPage) -> Bool {
        if newestPage == nil { newestPage = page }
        for item in page.items where fetchedByID[item.id] == nil {
            fetchedByID[item.id] = item
        }
        lastPage = page
        guard existingTail != nil else { return true }
        if !existingItemIDs.isDisjoint(with: page.items.map(\.id)) { return true }
        if let oldestFetched = fetchedByID.values.map(Self.cursor(for:)).min(),
           let existingTail,
           oldestFetched <= existingTail
        {
            return true
        }
        return page.hasOlder == false
    }

    var nextOlderCursor: RemoteTranscriptCursor? {
        guard lastPage?.hasOlder == true else { return nil }
        return lastPage?.olderCursor
    }

    func combinedPage(requestedRevision: UInt64?) throws -> RemoteTranscriptPage {
        guard let newestPage, let lastPage else { throw RemoteGatewayError.invalidResponse }
        return RemoteTranscriptPage(
            sessionID: newestPage.sessionID,
            items: Array(fetchedByID.values),
            hasMore: false,
            eventCursor: newestPage.eventCursor,
            pagingMode: .recentBackward,
            olderCursor: lastPage.olderCursor,
            hasOlder: lastPage.hasOlder,
            transcriptRevision: newestPage.transcriptRevision ?? lastPage.transcriptRevision ?? requestedRevision,
            transcriptRevisionEpoch: newestPage.transcriptRevisionEpoch ?? lastPage.transcriptRevisionEpoch,
            chatConfiguration: newestPage.chatConfiguration ?? lastPage.chatConfiguration
        )
    }

    private static func cursor(for item: RemoteTranscriptItem) -> RemoteTranscriptCursor {
        RemoteTranscriptCursor(
            sequenceIndex: item.sequenceIndex,
            timestamp: item.timestamp,
            itemID: item.id
        )
    }
}

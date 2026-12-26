import Foundation
import RepoPromptRemoteProtocol

struct RemoteSessionUnseenState: Equatable {
    var attentionRunState: RemoteRunState?
    var hasUnreadNarrative: Bool
    var markedAt: Date

    init(
        attentionRunState: RemoteRunState? = nil,
        hasUnreadNarrative: Bool = false,
        markedAt: Date = Date()
    ) {
        self.attentionRunState = attentionRunState
        self.hasUnreadNarrative = hasUnreadNarrative
        self.markedAt = markedAt
    }

    var isEmpty: Bool {
        attentionRunState == nil && !hasUnreadNarrative
    }
}

enum RemoteTranscriptRevisionDisposition: Equatable {
    case ignore
    case recordOnly
    case refreshLatest
    case markUnread
}

enum RemoteTranscriptRevisionReconciliation {
    static func disposition(
        incomingRevision: UInt64,
        knownRevision: UInt64?,
        loadedRevision: UInt64?,
        isVisible: Bool
    ) -> RemoteTranscriptRevisionDisposition {
        guard incomingRevision > (knownRevision ?? 0) else { return .ignore }
        if isVisible {
            if let loadedRevision, incomingRevision <= loadedRevision { return .recordOnly }
            return .refreshLatest
        }
        return .markUnread
    }

    static func isEpochReset(previous: RemoteSnapshot?, current: RemoteSnapshot) -> Bool {
        guard let previous else { return false }
        if previous.transcriptRevisionEpoch != current.transcriptRevisionEpoch,
           previous.transcriptRevisionEpoch != nil || current.transcriptRevisionEpoch != nil
        {
            return true
        }
        if previous.desktop.instanceID != current.desktop.instanceID
            || current.eventCursor < previous.eventCursor
        {
            return true
        }
        // Older CE builds have no epoch. An authoritative per-session decrease
        // is the only explicit restart signal they can provide.
        guard current.transcriptRevisionEpoch == nil else { return false }
        let previousRevisions = Dictionary(uniqueKeysWithValues: previous.sessions.compactMap { session in
            session.transcriptRevision.map { (session.sessionID, $0) }
        })
        return current.sessions.contains { session in
            guard let currentRevision = session.transcriptRevision,
                  let previousRevision = previousRevisions[session.sessionID]
            else { return false }
            return currentRevision < previousRevision
        }
    }
}

enum RemoteSessionUnseenProjection {
    static func reconcileRunTransitions(
        previous: [RemoteSessionSummary],
        current: [RemoteSessionSummary],
        existing: [UUID: RemoteSessionUnseenState],
        visibleSessionID: UUID?,
        isInitial: Bool,
        now: Date = Date()
    ) -> [UUID: RemoteSessionUnseenState] {
        let currentIDs = Set(current.map(\.sessionID))
        var result = existing.filter { currentIDs.contains($0.key) }
        guard !isInitial else { return result }
        let previousByID = previous.reduce(into: [UUID: RemoteSessionSummary]()) { values, session in
            if let old = values[session.sessionID], old.lastUpdatedAt >= session.lastUpdatedAt { return }
            values[session.sessionID] = session
        }
        for session in current where session.sessionID != visibleSessionID {
            guard let previousState = previousByID[session.sessionID]?.runState,
                  previousState != session.runState,
                  createsAttention(session.runState)
            else { continue }
            var unseen = result[session.sessionID] ?? RemoteSessionUnseenState(markedAt: now)
            unseen.attentionRunState = session.runState
            unseen.markedAt = now
            result[session.sessionID] = unseen
        }
        return result
    }

    static func markingNarrative(
        sessionID: UUID,
        in existing: [UUID: RemoteSessionUnseenState],
        now: Date = Date()
    ) -> [UUID: RemoteSessionUnseenState] {
        var result = existing
        var unseen = result[sessionID] ?? RemoteSessionUnseenState(markedAt: now)
        unseen.hasUnreadNarrative = true
        unseen.markedAt = now
        result[sessionID] = unseen
        return result
    }

    static func acknowledging(
        sessionID: UUID,
        in existing: [UUID: RemoteSessionUnseenState]
    ) -> [UUID: RemoteSessionUnseenState] {
        var result = existing
        result[sessionID] = nil
        return result
    }

    private static func createsAttention(_ state: RemoteRunState) -> Bool {
        switch state {
        case .waitingForInput, .blocked, .completed, .failed: true
        case .idle, .opening, .working, .cancelled: false
        }
    }
}

enum RemoteSessionSortOrder: String, CaseIterable, Identifiable, Hashable {
    case attentionFirst
    case mostRecent
    case oldestFirst
    case titleAscending
    case status

    static let storageKey = "RepoPromptRemote.sessionSortOrder"

    var id: Self { self }

    var title: String {
        switch self {
        case .attentionFirst: "Attention First"
        case .mostRecent: "Most Recent"
        case .oldestFirst: "Oldest First"
        case .titleAscending: "Title (A–Z)"
        case .status: "By Status"
        }
    }

    var shortLabel: String {
        switch self {
        case .attentionFirst: "Attention"
        case .mostRecent: "Recent"
        case .oldestFirst: "Oldest"
        case .titleAscending: "Title"
        case .status: "Status"
        }
    }

    var icon: String {
        switch self {
        case .attentionFirst: "bell.badge"
        case .mostRecent: "clock"
        case .oldestFirst: "clock.arrow.circlepath"
        case .titleAscending: "textformat.abc"
        case .status: "line.3.horizontal.decrease.circle"
        }
    }

    var showsSectionHeaders: Bool {
        switch self {
        case .attentionFirst, .status: true
        case .mostRecent, .oldestFirst, .titleAscending: false
        }
    }
}

enum RemoteSessionFilter: String, CaseIterable, Identifiable, Hashable {
    case all
    case activeAndAttention

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All"
        case .activeAndAttention: "Active"
        }
    }
}

enum RemoteSessionNavigationSection: String, CaseIterable, Identifiable, Hashable {
    case needsAttention
    case running
    case recent
    case completed
    case other

    var id: Self { self }

    var title: String {
        switch self {
        case .needsAttention: "Needs Attention"
        case .running: "Running"
        case .recent: "Recent"
        case .completed: "Completed"
        case .other: "Idle & Cancelled"
        }
    }

    var priority: Int {
        switch self {
        case .needsAttention: 0
        case .running: 1
        case .recent: 2
        case .completed: 3
        case .other: 4
        }
    }
}

struct RemoteSessionTreeState: Equatable, Hashable {
    var expandedNodeIDs: Set<UUID> = []
    var manuallyCollapsedNodeIDs: Set<UUID> = []

    func isExpanded(_ id: UUID, containsSelected: Bool) -> Bool {
        if manuallyCollapsedNodeIDs.contains(id) {
            return false
        }
        if expandedNodeIDs.contains(id) {
            return true
        }
        return containsSelected
    }

    mutating func toggleExpanded(_ id: UUID, isCurrentlyExpanded: Bool) {
        if isCurrentlyExpanded {
            expandedNodeIDs.remove(id)
            manuallyCollapsedNodeIDs.insert(id)
        } else {
            manuallyCollapsedNodeIDs.remove(id)
            expandedNodeIDs.insert(id)
        }
    }

    mutating func expandAll(parentIDs: some Sequence<UUID>) {
        let ids = Set(parentIDs)
        manuallyCollapsedNodeIDs.subtract(ids)
        expandedNodeIDs.formUnion(ids)
    }

    mutating func expandAll(rows: [RemoteSessionNavigationRow]) {
        expandAll(parentIDs: rows.filter(\.hasChildren).map(\.id))
    }

    mutating func collapseAll(parentIDs: some Sequence<UUID>) {
        let ids = Set(parentIDs)
        expandedNodeIDs.subtract(ids)
        manuallyCollapsedNodeIDs.formUnion(ids)
    }

    mutating func collapseAll(rows: [RemoteSessionNavigationRow]) {
        collapseAll(parentIDs: rows.filter(\.hasChildren).map(\.id))
    }

    @discardableResult
    mutating func revealAncestors(of sessionID: UUID, parentByID: [UUID: UUID]) -> Bool {
        var ancestors: [UUID] = []
        var visited: Set<UUID> = [sessionID]
        var cursor = parentByID[sessionID]
        while let ancestorID = cursor, visited.insert(ancestorID).inserted {
            ancestors.append(ancestorID)
            cursor = parentByID[ancestorID]
        }
        return reveal(ancestors: ancestors)
    }

    @discardableResult
    mutating func reveal(ancestors: some Sequence<UUID>) -> Bool {
        var changed = false
        for ancestorID in ancestors {
            if manuallyCollapsedNodeIDs.remove(ancestorID) != nil {
                changed = true
            }
        }
        return changed
    }
}

enum RemoteRelativeTimeFormatter {
    static func compactString(
        for date: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let interval = now.timeIntervalSince(date)
        if interval < 60 {
            return "now"
        }
        if interval < 3600 {
            return "\(Int(interval / 60))m"
        }
        if interval < 86_400 {
            return "\(Int(interval / 3600))h"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "Yesterday"
        }
        if interval < 7 * 86_400 {
            return "\(Int(interval / 86_400))d"
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(
                Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
                    .month(.abbreviated)
                    .day()
            )
        }
        return date.formatted(
            Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
                .month(.abbreviated)
                .day()
                .year()
        )
    }
}

enum RemoteSessionStatusPresentation: Equatable {
    case idle
    case opening
    case working
    case waiting(unseen: Bool)
    case blocked(unseen: Bool)
    case completed(unseen: Bool)
    case failed(unseen: Bool)
    case cancelled
    case unreadNarrative

    var isNeedsAttention: Bool {
        switch self {
        case .waiting, .blocked, .failed, .unreadNarrative: true
        case .completed(let unseen): unseen
        case .idle, .opening, .working, .cancelled: false
        }
    }

    var hasUnseenAttention: Bool {
        switch self {
        case .waiting(let unseen), .blocked(let unseen), .completed(let unseen), .failed(let unseen):
            return unseen
        case .unreadNarrative:
            return true
        case .idle, .opening, .working, .cancelled:
            return false
        }
    }

    var isRunning: Bool {
        switch self {
        case .opening, .working: true
        default: false
        }
    }

    var isActive: Bool {
        switch self {
        case .opening, .working, .waiting, .blocked, .failed: true
        case .idle, .completed, .cancelled, .unreadNarrative: false
        }
    }

    var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }
}

struct RemoteSessionNavigationRow: Identifiable, Equatable {
    let item: RemoteChatListItem
    let depth: Int
    let hasChildren: Bool
    let validParentID: UUID?
    let status: RemoteSessionStatusPresentation
    let unseenDescendantCount: Int
    let descendantCount: Int
    let directChildCount: Int
    let activeDescendantCount: Int
    let section: RemoteSessionNavigationSection
    let isCollapsed: Bool
    let canToggleExpansion: Bool
    let ancestorHasMoreSiblings: [Bool]
    let subtreeActivityAt: Date

    var id: UUID { item.id }

    /// Collapsed parents display their latest subtree activity so users immediately
    /// see why the tree is ordered where it is; expanded/leaf rows show their own time.
    var displayActivityAt: Date {
        (hasChildren && isCollapsed) ? subtreeActivityAt : item.lastActivityAt
    }

    func formattedRelativeTime(relativeTo now: Date = Date(), calendar: Calendar = .current) -> String {
        RemoteRelativeTimeFormatter.compactString(for: displayActivityAt, relativeTo: now, calendar: calendar)
    }

    func matches(_ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            item.title.localizedStandardContains(word)
                || item.detail?.localizedStandardContains(word) == true
                || item.preview?.localizedStandardContains(word) == true
        }
    }
}

struct RemoteSessionNavigationSectionGroup: Identifiable, Equatable {
    let section: RemoteSessionNavigationSection
    let rows: [RemoteSessionNavigationRow]

    var id: RemoteSessionNavigationSection { section }

    var rootCount: Int {
        rows.reduce(0) { $0 + ($1.depth == 0 ? 1 : 0) }
    }
}

struct RemoteSessionNavigationProjectionResult: Equatable {
    let rows: [RemoteSessionNavigationRow]
    let sections: [RemoteSessionNavigationSectionGroup]
    let allParentIDs: Set<UUID>
    let activeAndAttentionTreeCount: Int
    let totalTreeCount: Int
    let directSearchMatchIDs: Set<UUID>

    static let empty = RemoteSessionNavigationProjectionResult(
        rows: [],
        sections: [],
        allParentIDs: [],
        activeAndAttentionTreeCount: 0,
        totalTreeCount: 0,
        directSearchMatchIDs: []
    )

    var hasExpandableTrees: Bool { !allParentIDs.isEmpty }
    var hasCollapsedTrees: Bool { rows.contains(where: { $0.canToggleExpansion && $0.isCollapsed }) }
    var hasExpandedTrees: Bool { rows.contains(where: { $0.canToggleExpansion && !$0.isCollapsed }) }
}

/// Pure mobile navigation projection derived from authoritative session lineage
/// plus ephemeral phone-only unseen state.
enum RemoteSessionNavigationProjection {
    static func project(
        items: [RemoteChatListItem],
        sessions: [RemoteSessionSummary],
        selectedSessionID: UUID?,
        unseenBySessionID: [UUID: RemoteSessionUnseenState]
    ) -> [RemoteSessionNavigationRow] {
        projectResult(
            items: items,
            sessions: sessions,
            selectedSessionID: selectedSessionID,
            unseenBySessionID: unseenBySessionID,
            sortOrder: .mostRecent,
            filter: .all,
            expandedNodeIDs: [],
            manuallyCollapsedNodeIDs: [],
            searchQuery: "",
            collapseTreesByDefault: false
        ).rows
    }

    static func project(
        items: [RemoteChatListItem],
        sessions: [RemoteSessionSummary],
        selectedSessionID: UUID?,
        unseenBySessionID: [UUID: RemoteSessionUnseenState],
        sortOrder: RemoteSessionSortOrder,
        filter: RemoteSessionFilter = .all,
        expandedNodeIDs: Set<UUID> = [],
        manuallyCollapsedNodeIDs: Set<UUID> = [],
        searchQuery: String = "",
        collapseTreesByDefault: Bool = true
    ) -> [RemoteSessionNavigationRow] {
        projectResult(
            items: items,
            sessions: sessions,
            selectedSessionID: selectedSessionID,
            unseenBySessionID: unseenBySessionID,
            sortOrder: sortOrder,
            filter: filter,
            expandedNodeIDs: expandedNodeIDs,
            manuallyCollapsedNodeIDs: manuallyCollapsedNodeIDs,
            searchQuery: searchQuery,
            collapseTreesByDefault: collapseTreesByDefault
        ).rows
    }

    static func projectResult(
        items: [RemoteChatListItem],
        sessions: [RemoteSessionSummary],
        selectedSessionID: UUID?,
        unseenBySessionID: [UUID: RemoteSessionUnseenState],
        sortOrder: RemoteSessionSortOrder = .attentionFirst,
        filter: RemoteSessionFilter = .all,
        expandedNodeIDs: Set<UUID> = [],
        manuallyCollapsedNodeIDs: Set<UUID> = [],
        searchQuery: String = "",
        collapseTreesByDefault: Bool = true
    ) -> RemoteSessionNavigationProjectionResult {
        guard let workspaceID = items.first?.workspaceID else { return .empty }
        let deduplicated = deduplicate(items.filter { $0.workspaceID == workspaceID })
        guard !deduplicated.isEmpty else { return .empty }

        let itemsByID = Dictionary(uniqueKeysWithValues: deduplicated.map { ($0.id, $0) })
        let sessionByID = sessions
            .filter { itemsByID[$0.sessionID] != nil }
            .reduce(into: [UUID: RemoteSessionSummary]()) { result, session in
                guard session.workspaceID == workspaceID else { return }
                if let existing = result[session.sessionID], existing.lastUpdatedAt >= session.lastUpdatedAt {
                    return
                }
                result[session.sessionID] = session
            }

        var parentByID: [UUID: UUID] = [:]
        for (id, item) in itemsByID {
            guard let parentID = sessionByID[id]?.parentSessionID,
                  parentID != id,
                  let parent = itemsByID[parentID],
                  parent.workspaceID == item.workspaceID
            else { continue }
            parentByID[id] = parentID
        }

        let cycleMembers = cyclicSessionIDs(parentByID: parentByID, allIDs: Set(itemsByID.keys))
        let originalParents = parentByID
        for id in itemsByID.keys {
            var visited: Set<UUID> = []
            var ancestor: UUID? = id
            var reachesCycle = false
            while let current = ancestor, visited.insert(current).inserted {
                if cycleMembers.contains(current) {
                    reachesCycle = true
                    break
                }
                ancestor = originalParents[current]
            }
            if reachesCycle {
                // Match desktop fallback: reject every candidate edge whose
                // ancestor walk reaches malformed cyclic lineage.
                parentByID[id] = nil
            }
        }

        var childrenByID: [UUID: [UUID]] = [:]
        for (childID, parentID) in parentByID {
            childrenByID[parentID, default: []].append(childID)
        }

        let statusByID: [UUID: RemoteSessionStatusPresentation] = Dictionary(
            uniqueKeysWithValues: itemsByID.map { id, item in
                let session = sessionByID[id]
                let unseen = unseenBySessionID[id]
                return (id, status(runState: session?.runState ?? item.runState, unseen: unseen))
            }
        )

        var subtreeActivityCache: [UUID: Date] = [:]
        func subtreeActivity(_ id: UUID) -> Date {
            if let cached = subtreeActivityCache[id] { return cached }
            var latest = itemsByID[id]?.lastActivityAt ?? .distantPast
            for child in childrenByID[id] ?? [] {
                latest = max(latest, subtreeActivity(child))
            }
            subtreeActivityCache[id] = latest
            return latest
        }

        var subtreeNodeCountCache: [UUID: Int] = [:]
        func subtreeNodeCount(_ id: UUID) -> Int {
            if let cached = subtreeNodeCountCache[id] { return cached }
            let total = 1 + (childrenByID[id] ?? []).reduce(0) { $0 + subtreeNodeCount($1) }
            subtreeNodeCountCache[id] = total
            return total
        }

        var descendantUnseenCache: [UUID: Int] = [:]
        func unseenCountIncludingSelf(_ id: UUID) -> Int {
            if let cached = descendantUnseenCache[id] { return cached }
            let own = statusByID[id]?.hasUnseenAttention == true ? 1 : 0
            let total = own + (childrenByID[id] ?? []).reduce(0) { $0 + unseenCountIncludingSelf($1) }
            descendantUnseenCache[id] = total
            return total
        }

        var activeCountCache: [UUID: Int] = [:]
        func activeCountIncludingSelf(_ id: UUID) -> Int {
            if let cached = activeCountCache[id] { return cached }
            let own = statusByID[id]?.isActive == true ? 1 : 0
            let total = own + (childrenByID[id] ?? []).reduce(0) { $0 + activeCountIncludingSelf($1) }
            activeCountCache[id] = total
            return total
        }

        struct SubtreeFlags {
            let needsAttention: Bool
            let hasUnseenAttention: Bool
            let isRunning: Bool
            let isCompleted: Bool

            var isActiveOrAttention: Bool {
                needsAttention || isRunning
            }
        }

        var subtreeFlagsCache: [UUID: SubtreeFlags] = [:]
        func subtreeFlags(_ id: UUID) -> SubtreeFlags {
            if let cached = subtreeFlagsCache[id] { return cached }
            let own = statusByID[id] ?? .idle
            var needsAttention = own.isNeedsAttention
            var hasUnseenAttention = own.hasUnseenAttention
            var isRunning = own.isRunning
            var isCompleted = own.isCompleted
            for child in childrenByID[id] ?? [] {
                let childFlags = subtreeFlags(child)
                needsAttention = needsAttention || childFlags.needsAttention
                hasUnseenAttention = hasUnseenAttention || childFlags.hasUnseenAttention
                isRunning = isRunning || childFlags.isRunning
                isCompleted = isCompleted || childFlags.isCompleted
            }
            let result = SubtreeFlags(
                needsAttention: needsAttention,
                hasUnseenAttention: hasUnseenAttention,
                isRunning: isRunning,
                isCompleted: isCompleted
            )
            subtreeFlagsCache[id] = result
            return result
        }

        func sectionForSubtree(_ id: UUID) -> RemoteSessionNavigationSection {
            let flags = subtreeFlags(id)
            switch sortOrder {
            case .attentionFirst:
                if flags.needsAttention { return .needsAttention }
                if flags.isRunning { return .running }
                return .recent
            case .status:
                if flags.needsAttention { return .needsAttention }
                if flags.isRunning { return .running }
                if flags.isCompleted { return .completed }
                return .other
            case .mostRecent, .oldestFirst, .titleAscending:
                return .recent
            }
        }

        func orderedBeforeNode(_ lhs: UUID, _ rhs: UUID) -> Bool {
            let lhsActivity = subtreeActivity(lhs)
            let rhsActivity = subtreeActivity(rhs)
            switch sortOrder {
            case .attentionFirst, .status:
                let lhsSection = sectionForSubtree(lhs)
                let rhsSection = sectionForSubtree(rhs)
                if lhsSection.priority != rhsSection.priority {
                    return lhsSection.priority < rhsSection.priority
                }
                if lhsSection == .needsAttention {
                    let lhsUnseen = subtreeFlags(lhs).hasUnseenAttention
                    let rhsUnseen = subtreeFlags(rhs).hasUnseenAttention
                    if lhsUnseen != rhsUnseen {
                        return lhsUnseen
                    }
                }
                if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
                return lhs.uuidString < rhs.uuidString
            case .mostRecent:
                if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
                return lhs.uuidString < rhs.uuidString
            case .oldestFirst:
                if lhsActivity != rhsActivity { return lhsActivity < rhsActivity }
                return lhs.uuidString < rhs.uuidString
            case .titleAscending:
                let lhsTitle = itemsByID[lhs]?.title ?? ""
                let rhsTitle = itemsByID[rhs]?.title ?? ""
                let comparison = lhsTitle.localizedStandardCompare(rhsTitle)
                if comparison != .orderedSame {
                    return comparison == .orderedAscending
                }
                if lhsActivity != rhsActivity { return lhsActivity > rhsActivity }
                return lhs.uuidString < rhs.uuidString
            }
        }

        // The comparator reads childrenByID to rank subtrees. Finish sorting
        // each sibling list before taking write access to the dictionary.
        for (parentID, children) in childrenByID where children.count > 1 {
            childrenByID[parentID] = children.sorted(by: orderedBeforeNode)
        }

        let allRoots = itemsByID.keys.filter { parentByID[$0] == nil }.sorted(by: orderedBeforeNode)
        let totalTreeCount = allRoots.count
        let activeAndAttentionTreeCount = allRoots.reduce(0) { count, rootID in
            count + (subtreeFlags(rootID).isActiveOrAttention ? 1 : 0)
        }

        let filteredRoots: [UUID] = switch filter {
        case .all:
            allRoots
        case .activeAndAttention:
            allRoots.filter { subtreeFlags($0).isActiveOrAttention }
        }

        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !trimmedQuery.isEmpty
        var directSearchMatchIDs: Set<UUID> = []
        var matchingDescendantCache: [UUID: Bool] = [:]

        if isSearching {
            for (id, item) in itemsByID where itemMatchesQuery(item, query: trimmedQuery) {
                directSearchMatchIDs.insert(id)
            }
        }

        func hasMatchingDescendant(_ id: UUID) -> Bool {
            if let cached = matchingDescendantCache[id] { return cached }
            var found = false
            for child in childrenByID[id] ?? [] {
                if directSearchMatchIDs.contains(child) || hasMatchingDescendant(child) {
                    found = true
                    break
                }
            }
            matchingDescendantCache[id] = found
            return found
        }

        var selectedAncestorIDs: Set<UUID> = []
        if let selectedSessionID, itemsByID[selectedSessionID] != nil {
            var cursor = parentByID[selectedSessionID]
            while let ancestorID = cursor {
                selectedAncestorIDs.insert(ancestorID)
                cursor = parentByID[ancestorID]
            }
        }

        let treeState = RemoteSessionTreeState(
            expandedNodeIDs: expandedNodeIDs,
            manuallyCollapsedNodeIDs: manuallyCollapsedNodeIDs
        )

        var allParentIDs: Set<UUID> = []
        if !isSearching {
            func collectParentIDs(_ id: UUID) {
                let children = childrenByID[id] ?? []
                guard !children.isEmpty else { return }
                allParentIDs.insert(id)
                for child in children {
                    collectParentIDs(child)
                }
            }
            for root in filteredRoots {
                collectParentIDs(root)
            }
        }

        var rows: [RemoteSessionNavigationRow] = []

        func emit(
            _ id: UUID,
            depth: Int,
            rootSection: RemoteSessionNavigationSection,
            ancestorHasMoreSiblings: [Bool]
        ) {
            guard let item = itemsByID[id] else { return }
            let children = childrenByID[id] ?? []
            let hasChildren = !children.isEmpty
            let visibleChildren: [UUID]
            let isExpanded: Bool
            let canToggleExpansion: Bool

            if !hasChildren {
                visibleChildren = []
                isExpanded = false
                canToggleExpansion = false
            } else if isSearching {
                let matchingChildren = children.filter {
                    directSearchMatchIDs.contains($0) || hasMatchingDescendant($0)
                }
                if !matchingChildren.isEmpty {
                    visibleChildren = matchingChildren
                    isExpanded = true
                    canToggleExpansion = false
                } else {
                    isExpanded = treeState.expandedNodeIDs.contains(id)
                        && !treeState.manuallyCollapsedNodeIDs.contains(id)
                    visibleChildren = isExpanded ? children : []
                    canToggleExpansion = true
                }
            } else if !collapseTreesByDefault {
                visibleChildren = children
                isExpanded = true
                canToggleExpansion = false
            } else {
                isExpanded = treeState.isExpanded(id, containsSelected: selectedAncestorIDs.contains(id))
                visibleChildren = isExpanded ? children : []
                canToggleExpansion = true
            }

            rows.append(RemoteSessionNavigationRow(
                item: item,
                depth: depth,
                hasChildren: hasChildren,
                validParentID: parentByID[id],
                status: statusByID[id] ?? .idle,
                unseenDescendantCount: children.reduce(0) { $0 + unseenCountIncludingSelf($1) },
                descendantCount: subtreeNodeCount(id) - 1,
                directChildCount: children.count,
                activeDescendantCount: children.reduce(0) { $0 + activeCountIncludingSelf($1) },
                section: rootSection,
                isCollapsed: hasChildren && !isExpanded,
                canToggleExpansion: canToggleExpansion,
                ancestorHasMoreSiblings: ancestorHasMoreSiblings,
                subtreeActivityAt: subtreeActivity(id)
            ))

            for (index, child) in visibleChildren.enumerated() {
                let hasMoreSiblings = index < visibleChildren.count - 1
                emit(
                    child,
                    depth: depth + 1,
                    rootSection: rootSection,
                    ancestorHasMoreSiblings: ancestorHasMoreSiblings + [hasMoreSiblings]
                )
            }
        }

        for root in filteredRoots {
            if isSearching, !directSearchMatchIDs.contains(root), !hasMatchingDescendant(root) {
                continue
            }
            emit(
                root,
                depth: 0,
                rootSection: sectionForSubtree(root),
                ancestorHasMoreSiblings: []
            )
        }

        var sections: [RemoteSessionNavigationSectionGroup] = []
        for row in rows {
            if let lastIndex = sections.indices.last, sections[lastIndex].section == row.section {
                let existing = sections[lastIndex]
                sections[lastIndex] = RemoteSessionNavigationSectionGroup(
                    section: existing.section,
                    rows: existing.rows + [row]
                )
            } else {
                sections.append(RemoteSessionNavigationSectionGroup(
                    section: row.section,
                    rows: [row]
                ))
            }
        }

        let visibleDirectMatches = directSearchMatchIDs.intersection(Set(rows.map(\.id)))

        return RemoteSessionNavigationProjectionResult(
            rows: rows,
            sections: sections,
            allParentIDs: allParentIDs,
            activeAndAttentionTreeCount: activeAndAttentionTreeCount,
            totalTreeCount: totalTreeCount,
            directSearchMatchIDs: visibleDirectMatches
        )
    }

    static func selectionID(current: UUID?, chatIDs: [UUID], allowsInitialSelection: Bool) -> UUID? {
        if let current, chatIDs.contains(current) { return current }
        return allowsInitialSelection ? chatIDs.first : nil
    }

    private static func itemMatchesQuery(_ item: RemoteChatListItem, query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            item.title.localizedStandardContains(word)
                || item.detail?.localizedStandardContains(word) == true
                || item.preview?.localizedStandardContains(word) == true
        }
    }

    private static func deduplicate(_ items: [RemoteChatListItem]) -> [RemoteChatListItem] {
        Array(items.reduce(into: [UUID: RemoteChatListItem]()) { result, item in
            if let existing = result[item.id] {
                if orderedBefore(item, existing) { result[item.id] = item }
            } else {
                result[item.id] = item
            }
        }.values)
    }

    private static func orderedBefore(_ lhs: RemoteChatListItem, _ rhs: RemoteChatListItem) -> Bool {
        if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt > rhs.lastActivityAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func cyclicSessionIDs(
        parentByID: [UUID: UUID],
        allIDs: Set<UUID>
    ) -> Set<UUID> {
        var cycleMembers: Set<UUID> = []
        var globallyVisited: Set<UUID> = []

        for start in allIDs where !globallyVisited.contains(start) {
            var path: [UUID] = []
            var indexByID: [UUID: Int] = [:]
            var current: UUID? = start
            while let id = current, !globallyVisited.contains(id) {
                if let cycleStart = indexByID[id] {
                    cycleMembers.formUnion(path[cycleStart...])
                    break
                }
                indexByID[id] = path.count
                path.append(id)
                current = parentByID[id]
            }
            globallyVisited.formUnion(path)
        }
        return cycleMembers
    }

    private static func status(
        runState: RemoteRunState,
        unseen: RemoteSessionUnseenState?
    ) -> RemoteSessionStatusPresentation {
        switch runState {
        case .opening: return .opening
        case .working: return .working
        default: break
        }

        switch unseen?.attentionRunState {
        case .failed?: return .failed(unseen: true)
        case .waitingForInput?: return .waiting(unseen: true)
        case .blocked?: return .blocked(unseen: true)
        case .completed?: return .completed(unseen: true)
        default: break
        }
        if unseen?.hasUnreadNarrative == true { return .unreadNarrative }

        switch runState {
        case .idle: return .idle
        case .opening: return .opening
        case .working: return .working
        case .waitingForInput: return .waiting(unseen: false)
        case .blocked: return .blocked(unseen: false)
        case .completed: return .completed(unseen: false)
        case .failed: return .failed(unseen: false)
        case .cancelled: return .cancelled
        }
    }
}

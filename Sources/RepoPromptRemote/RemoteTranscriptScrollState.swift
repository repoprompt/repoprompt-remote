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
}

/// Non-observable reference storage for high-frequency scroll metrics and visibility
/// tracking so 60/120 Hz scrolling never triggers SwiftUI body invalidations.
@MainActor
final class RemoteTranscriptScrollStorage {
    var visibleItemIDs: Set<UUID> = []
    var transcriptBottom: CGFloat?
    var viewportBottom: CGFloat = 0
    var isUserScrolling = false
    var wantsFollowAfterScroll = false

    private var followScrollScheduled = false
    private var sessionGeneration: UInt64 = 0

    func reset() {
        sessionGeneration &+= 1
        visibleItemIDs.removeAll(keepingCapacity: true)
        transcriptBottom = nil
        isUserScrolling = false
        wantsFollowAfterScroll = false
        followScrollScheduled = false
    }

    func scheduleFollowScroll(
        reduceMotion: Bool,
        shouldFollow: @escaping @MainActor () -> Bool,
        perform: @escaping @MainActor () -> Void
    ) {
        guard !followScrollScheduled else { return }
        followScrollScheduled = true
        let generation = sessionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            self.followScrollScheduled = false
            guard shouldFollow() else { return }
            if reduceMotion {
                perform()
            } else {
                withAnimation(.easeOut(duration: 0.18)) {
                    perform()
                }
            }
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

@available(iOS 18.0, *)
struct RemoteTranscriptScrollMetrics: Equatable {
    let isNearBottom: Bool
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let bottomInset: CGFloat

    init(_ geometry: ScrollGeometry) {
        contentHeight = geometry.contentSize.height
        viewportHeight = geometry.containerSize.height
        bottomInset = geometry.contentInsets.bottom
        // The visible rect spans the full scroll view, including the composer inset.
        isNearBottom = contentHeight + bottomInset - geometry.visibleRect.maxY <= RemoteTranscriptFollowState.bottomTolerance
    }
}

import Foundation

/// Reduces a single snapshot-poll batch to the latest state for entities whose
/// events are state projections. Lifecycle and interaction events remain
/// discrete so a client never loses an attention transition.
public enum RemoteEventCoalescer {
    private enum Key: Hashable {
        case authorization
        case catalog
        case workspace(String)
        case session(UUID)
        case transcript(UUID)
    }

    public static func coalesce(_ events: [RemoteEvent]) -> [RemoteEvent] {
        var lastIndexByKey: [Key: Int] = [:]
        lastIndexByKey.reserveCapacity(events.count)

        for (index, event) in events.enumerated() {
            if let key = key(for: event) {
                lastIndexByKey[key] = index
            }
        }

        var result: [RemoteEvent] = []
        result.reserveCapacity(events.count)

        for (index, event) in events.enumerated() {
            if let key = key(for: event), lastIndexByKey[key] != index {
                continue
            }
            result.append(event)
        }
        return result
    }

    private static func key(for event: RemoteEvent) -> Key? {
        switch event.type {
        case .authorizationChanged:
            return .authorization
        case .catalogChanged:
            return .catalog
        case .workspaceOpening, .workspaceReady:
            guard let workspaceID = event.workspaceID else { return nil }
            return .workspace(workspaceID)
        case .sessionUpdated, .runProgressed:
            guard let sessionID = event.sessionID else { return nil }
            return .session(sessionID)
        case .transcriptItemsAppended:
            guard let sessionID = event.sessionID else { return nil }
            return .transcript(sessionID)
        default:
            return nil
        }
    }
}

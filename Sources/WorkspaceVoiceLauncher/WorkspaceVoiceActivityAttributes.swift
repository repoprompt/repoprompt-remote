import Foundation

/// The only call data allowed on the Dashboard, Lock Screen or other system surfaces.
enum WorkspaceVoiceGlanceStatus: String, Codable, Hashable {
    case connecting
    case connected
    case muted
    case reconnecting
    case unavailable

    init(mediaReady: Bool, hasConnected: Bool, isMuted: Bool) {
        if mediaReady {
            self = isMuted ? .muted : .connected
        } else {
            self = hasConnected ? .reconnecting : .connecting
        }
    }

    func displayed(isStale: Bool) -> Self {
        isStale ? .unavailable : self
    }
}

/// Refresh on a phase change or a bounded heartbeat, not on every voice status RPC.
struct WorkspaceVoiceGlanceUpdates {
    private static let refreshInterval: TimeInterval = 10
    private static let staleInterval: TimeInterval = 25

    private var lastStatus: WorkspaceVoiceGlanceStatus?
    private var lastUpdate: Date?

    mutating func staleDateForUpdate(_ status: WorkspaceVoiceGlanceStatus, now: Date) -> Date? {
        if lastStatus == status, let lastUpdate,
           (0 ..< Self.refreshInterval).contains(now.timeIntervalSince(lastUpdate)) {
            return nil
        }
        lastStatus = status
        lastUpdate = now
        return now.addingTimeInterval(Self.staleInterval)
    }
}

#if os(iOS)
import ActivityKit

struct WorkspaceVoiceActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let status: WorkspaceVoiceGlanceStatus
    }
}
#endif

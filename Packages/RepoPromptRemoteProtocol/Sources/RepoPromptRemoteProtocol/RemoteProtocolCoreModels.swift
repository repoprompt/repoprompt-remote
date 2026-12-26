import Foundation

/// The version of the RepoPrompt-specific mobile remote protocol.
///
/// This is intentionally separate from the MCP protocol version. A remote client
/// is a first-class RepoPrompt control surface, not a generic MCP client.
public enum RemoteProtocol {
    public static let minimumSupportedVersion = 1
    public static let currentVersion = 1
    public static let irohALPN = "repoprompt-remote/1"

    public static func supports(_ version: Int) -> Bool {
        (minimumSupportedVersion ... currentVersion).contains(version)
    }
}

public struct RemotePairingResponse: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let desktop: RemoteDesktopSummary
    public let deviceID: String
    public let credential: String
    public let credentialExpiresAt: Date?

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        desktop: RemoteDesktopSummary,
        deviceID: String,
        credential: String,
        credentialExpiresAt: Date? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.desktop = desktop
        self.deviceID = deviceID
        self.credential = credential
        self.credentialExpiresAt = credentialExpiresAt
    }
}

public struct RemoteUnpairResponse: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let unpaired: Bool

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        unpaired: Bool = true
    ) {
        self.protocolVersion = protocolVersion
        self.unpaired = unpaired
    }
}

public struct RemoteErrorResponse: Codable, Sendable, Equatable, Error {
    public let code: String
    public let message: String
    public let retryable: Bool

    public init(code: String, message: String, retryable: Bool = false) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public enum RemoteAuthorityLevel: Int, Codable, Comparable, Sendable {
    case observe = 0
    case respond = 1
    case control = 2
    case danger = 3

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct RemoteAuthorizationState: Codable, Sendable, Equatable {
    public let defaultLevel: RemoteAuthorityLevel

    public init(defaultLevel: RemoteAuthorityLevel = .observe) {
        self.defaultLevel = defaultLevel
    }

    public func effectiveLevel() -> RemoteAuthorityLevel {
        defaultLevel
    }

    public func allows(_ requiredLevel: RemoteAuthorityLevel) -> Bool {
        defaultLevel >= requiredLevel
    }
}

public enum RemoteRunState: String, Codable, Sendable {
    case idle
    case opening
    case working
    case waitingForInput = "waiting_for_input"
    case blocked
    case completed
    case failed
    case cancelled
}

public enum RemoteAttentionKind: String, Codable, Sendable {
    case agentNeedsInput = "agent_needs_input"
    case approvalRequired = "approval_required"
    case completed
    case failed
}

public struct RemoteDesktopSummary: Codable, Sendable, Equatable {
    public let instanceID: String
    public let displayName: String
    public let appVersion: String
    public let isAvailable: Bool
    public let lastSeenAt: Date?

    public init(
        instanceID: String,
        displayName: String,
        appVersion: String,
        isAvailable: Bool,
        lastSeenAt: Date? = nil
    ) {
        self.instanceID = instanceID
        self.displayName = displayName
        self.appVersion = appVersion
        self.isAvailable = isAvailable
        self.lastSeenAt = lastSeenAt
    }
}

public struct RemoteConnectionSummary: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        case disconnected
        case discovering
        case connecting
        case connected
        case reconnecting
    }

    public let state: State
    public let transport: String
    public let lastConnectedAt: Date?

    public init(state: State, transport: String = "iroh", lastConnectedAt: Date? = nil) {
        self.state = state
        self.transport = transport
        self.lastConnectedAt = lastConnectedAt
    }
}

public struct RemoteDiagnostics: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let gatewayState: String
    public let lastRequestAt: Date?
    public let lastSuccessfulRequestAt: Date?
    public let lastSnapshotAt: Date?
    public let lastEventCursor: UInt64
    public let pairedDevice: Bool
    public let notificationRegistration: Bool
    public let notificationRelayConfigured: Bool
    public let notificationLastAttemptAt: Date?
    public let notificationLastError: String?
    public let irohState: String?
    public let irohEndpointID: String?
    public let irohPath: RemoteIrohPathKind?
    public let irohActivePeerCount: Int?
    public let irohLastTransitionAt: Date?
    public let irohLastError: String?

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        gatewayState: String,
        lastRequestAt: Date? = nil,
        lastSuccessfulRequestAt: Date? = nil,
        lastSnapshotAt: Date? = nil,
        lastEventCursor: UInt64 = 0,
        pairedDevice: Bool,
        notificationRegistration: Bool = false,
        notificationRelayConfigured: Bool = false,
        notificationLastAttemptAt: Date? = nil,
        notificationLastError: String? = nil,
        irohState: String? = nil,
        irohEndpointID: String? = nil,
        irohPath: RemoteIrohPathKind? = nil,
        irohActivePeerCount: Int? = nil,
        irohLastTransitionAt: Date? = nil,
        irohLastError: String? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.gatewayState = gatewayState
        self.lastRequestAt = lastRequestAt
        self.lastSuccessfulRequestAt = lastSuccessfulRequestAt
        self.lastSnapshotAt = lastSnapshotAt
        self.lastEventCursor = lastEventCursor
        self.pairedDevice = pairedDevice
        self.notificationRegistration = notificationRegistration
        self.notificationRelayConfigured = notificationRelayConfigured
        self.notificationLastAttemptAt = notificationLastAttemptAt
        self.notificationLastError = notificationLastError
        self.irohState = irohState
        self.irohEndpointID = irohEndpointID
        self.irohPath = irohPath
        self.irohActivePeerCount = irohActivePeerCount
        self.irohLastTransitionAt = irohLastTransitionAt
        self.irohLastError = irohLastError
    }
}

public struct RemoteWorkspaceSummary: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let name: String
    public let repositoryRootSummary: String?
    public let isOpen: Bool
    public let activeSessionIDs: [UUID]
    public let lastActivityAt: Date?
    public let supportsPresentationControl: Bool?

    public init(
        workspaceID: String,
        name: String,
        repositoryRootSummary: String? = nil,
        isOpen: Bool,
        activeSessionIDs: [UUID] = [],
        lastActivityAt: Date? = nil,
        supportsPresentationControl: Bool? = nil
    ) {
        self.workspaceID = workspaceID
        self.name = name
        self.repositoryRootSummary = repositoryRootSummary
        self.isOpen = isOpen
        self.activeSessionIDs = activeSessionIDs
        self.lastActivityAt = lastActivityAt
        self.supportsPresentationControl = supportsPresentationControl
    }
}

/// The requested workspace state, echoed by the Mac once it observes that state.
public struct RemoteWorkspacePresentation: Codable, Sendable, Equatable {
    public let workspaceID: UUID
    public let isOpen: Bool

    public init(workspaceID: UUID, isOpen: Bool) {
        self.workspaceID = workspaceID
        self.isOpen = isOpen
    }
}

public struct RemoteAttentionItem: Codable, Sendable, Equatable {
    public let id: UUID
    public let kind: RemoteAttentionKind
    public let sessionID: UUID
    public let title: String
    public let sanitizedPreview: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: RemoteAttentionKind,
        sessionID: UUID,
        title: String,
        sanitizedPreview: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.sessionID = sessionID
        self.title = title
        self.sanitizedPreview = sanitizedPreview
        self.createdAt = createdAt
    }
}

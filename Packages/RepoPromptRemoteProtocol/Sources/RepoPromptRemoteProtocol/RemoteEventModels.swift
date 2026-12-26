import Foundation

public enum RemoteEventType: String, Codable, Sendable {
    case workspaceOpening = "workspace_opening"
    case workspaceReady = "workspace_ready"
    case sessionCreated = "session_created"
    case sessionUpdated = "session_updated"
    case runStarted = "run_started"
    case runProgressed = "run_progressed"
    case runWaitingForInput = "run_waiting_for_input"
    case runCompleted = "run_completed"
    case runFailed = "run_failed"
    case runCancelled = "run_cancelled"
    case transcriptItemsAppended = "transcript_items_appended"
    case interactionCreated = "interaction_created"
    case interactionResolved = "interaction_resolved"
    case childSessionCreated = "child_session_created"
    case catalogChanged = "catalog_changed"
    case authorizationChanged = "authorization_changed"
}

public enum RemoteEventPayload: Codable, Sendable, Equatable {
    case empty
    case workspace(RemoteWorkspaceSummary)
    case session(RemoteSessionSummary)
    case attention(RemoteAttentionItem)
    case attentionRemoved(UUID)
    case authorization(RemoteAuthorizationState)
    case catalog(RemoteCatalogPayload)
    case text(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case workspace
        case session
        case attention
        case attentionID
        case authorization
        case catalog
        case text
    }

    private enum Kind: String, Codable {
        case empty
        case workspace
        case session
        case attention
        case attentionRemoved
        case authorization
        case catalog
        case text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .empty:
            try container.encode(Kind.empty, forKey: .kind)
        case let .workspace(value):
            try container.encode(Kind.workspace, forKey: .kind)
            try container.encode(value, forKey: .workspace)
        case let .session(value):
            try container.encode(Kind.session, forKey: .kind)
            try container.encode(value, forKey: .session)
        case let .attention(value):
            try container.encode(Kind.attention, forKey: .kind)
            try container.encode(value, forKey: .attention)
        case let .attentionRemoved(id):
            try container.encode(Kind.attentionRemoved, forKey: .kind)
            try container.encode(id, forKey: .attentionID)
        case let .authorization(value):
            try container.encode(Kind.authorization, forKey: .kind)
            try container.encode(value, forKey: .authorization)
        case let .catalog(value):
            try container.encode(Kind.catalog, forKey: .kind)
            try container.encode(value, forKey: .catalog)
        case let .text(value):
            try container.encode(Kind.text, forKey: .kind)
            try container.encode(value, forKey: .text)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .empty:
            self = .empty
        case .workspace:
            self = .workspace(try container.decode(RemoteWorkspaceSummary.self, forKey: .workspace))
        case .session:
            self = .session(try container.decode(RemoteSessionSummary.self, forKey: .session))
        case .attention:
            self = .attention(try container.decode(RemoteAttentionItem.self, forKey: .attention))
        case .attentionRemoved:
            self = .attentionRemoved(try container.decode(UUID.self, forKey: .attentionID))
        case .authorization:
            self = .authorization(try container.decode(RemoteAuthorizationState.self, forKey: .authorization))
        case .catalog:
            self = .catalog(try container.decode(RemoteCatalogPayload.self, forKey: .catalog))
        case .text:
            self = .text(try container.decode(String.self, forKey: .text))
        }
    }
}

public struct RemoteEvent: Codable, Sendable, Equatable {
    public let desktopInstanceID: String
    public let sequence: UInt64
    public let eventID: UUID
    public let timestamp: Date
    public let type: RemoteEventType
    public let payloadVersion: Int
    public let workspaceID: String?
    public let sessionID: UUID?
    public let payload: RemoteEventPayload

    public init(
        desktopInstanceID: String,
        sequence: UInt64 = 0,
        eventID: UUID = UUID(),
        timestamp: Date = Date(),
        type: RemoteEventType,
        payloadVersion: Int = 1,
        workspaceID: String? = nil,
        sessionID: UUID? = nil,
        payload: RemoteEventPayload = .empty
    ) {
        self.desktopInstanceID = desktopInstanceID
        self.sequence = sequence
        self.eventID = eventID
        self.timestamp = timestamp
        self.type = type
        self.payloadVersion = payloadVersion
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        self.payload = payload
    }

    public func assigning(sequence: UInt64) -> Self {
        Self(
            desktopInstanceID: desktopInstanceID,
            sequence: sequence,
            eventID: eventID,
            timestamp: timestamp,
            type: type,
            payloadVersion: payloadVersion,
            workspaceID: workspaceID,
            sessionID: sessionID,
            payload: payload
        )
    }
}

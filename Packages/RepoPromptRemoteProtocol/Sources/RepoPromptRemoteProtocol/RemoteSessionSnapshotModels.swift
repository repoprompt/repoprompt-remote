import Foundation

public struct RemoteSessionSummary: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let workspaceID: String
    public let composeTabID: UUID?
    public let parentSessionID: UUID?
    public let sessionName: String?
    public let workflow: String?
    public let workflowID: String?
    public let runStartedAt: Date?
    public let transcriptRevision: UInt64?
    public let agent: String?
    public let model: String?
    public let reasoningEffort: String?
    public let configurationControls: RemoteSessionConfigurationControls?
    public let runState: RemoteRunState
    public let lifecycleStage: String?
    public let latestMeaningfulActivity: String?
    public let pendingInteraction: RemoteInteractionSummary?
    public let childSessionIDs: [UUID]
    public let worktreeSummary: String?
    public let mergeAttention: String?
    public let failureSummary: String?
    public let lastUpdatedAt: Date
    public let isLive: Bool

    public init(
        sessionID: UUID,
        workspaceID: String,
        composeTabID: UUID? = nil,
        parentSessionID: UUID? = nil,
        sessionName: String? = nil,
        workflow: String? = nil,
        workflowID: String? = nil,
        runStartedAt: Date? = nil,
        transcriptRevision: UInt64? = nil,
        agent: String? = nil,
        model: String? = nil,
        reasoningEffort: String? = nil,
        configurationControls: RemoteSessionConfigurationControls? = nil,
        runState: RemoteRunState,
        lifecycleStage: String? = nil,
        latestMeaningfulActivity: String? = nil,
        pendingInteraction: RemoteInteractionSummary? = nil,
        childSessionIDs: [UUID] = [],
        worktreeSummary: String? = nil,
        mergeAttention: String? = nil,
        failureSummary: String? = nil,
        lastUpdatedAt: Date = Date(),
        isLive: Bool
    ) {
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.composeTabID = composeTabID
        self.parentSessionID = parentSessionID
        self.sessionName = sessionName
        self.workflow = workflow
        self.workflowID = workflowID
        self.runStartedAt = runStartedAt
        self.transcriptRevision = transcriptRevision
        self.agent = agent
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.configurationControls = configurationControls
        self.runState = runState
        self.lifecycleStage = lifecycleStage
        self.latestMeaningfulActivity = latestMeaningfulActivity
        self.pendingInteraction = pendingInteraction
        self.childSessionIDs = childSessionIDs
        self.worktreeSummary = worktreeSummary
        self.mergeAttention = mergeAttention
        self.failureSummary = failureSummary
        self.lastUpdatedAt = lastUpdatedAt
        self.isLive = isLive
    }
}

public struct RemoteSnapshot: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let desktop: RemoteDesktopSummary
    public let connection: RemoteConnectionSummary
    public let authorization: RemoteAuthorizationState
    public let workspaces: [RemoteWorkspaceSummary]
    public let sessions: [RemoteSessionSummary]
    public let attentionItems: [RemoteAttentionItem]
    public let workflowCatalog: [RemoteWorkflowDescriptor]
    public let agentCatalog: [RemoteAgentDescriptor]
    public let agentCatalogMetadata: RemoteCatalogMetadata?
    public let eventCursor: UInt64
    /// Identifies the process-lifetime epoch in which transcript revisions are
    /// monotonic. Absent when connected to an older CE build.
    public let transcriptRevisionEpoch: UUID?

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        desktop: RemoteDesktopSummary,
        connection: RemoteConnectionSummary,
        authorization: RemoteAuthorizationState,
        workspaces: [RemoteWorkspaceSummary] = [],
        sessions: [RemoteSessionSummary] = [],
        attentionItems: [RemoteAttentionItem] = [],
        workflowCatalog: [RemoteWorkflowDescriptor] = [],
        agentCatalog: [RemoteAgentDescriptor] = [],
        agentCatalogMetadata: RemoteCatalogMetadata? = nil,
        eventCursor: UInt64 = 0,
        transcriptRevisionEpoch: UUID? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.desktop = desktop
        self.connection = connection
        self.authorization = authorization
        self.workspaces = workspaces
        self.sessions = sessions
        self.attentionItems = attentionItems
        self.workflowCatalog = workflowCatalog
        self.agentCatalog = agentCatalog
        self.agentCatalogMetadata = agentCatalogMetadata
        self.eventCursor = eventCursor
        self.transcriptRevisionEpoch = transcriptRevisionEpoch
    }
}

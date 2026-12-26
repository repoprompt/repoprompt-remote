import Foundation

public enum RemoteCommandOperation: String, Codable, Sendable {
    case startRun = "start_run"
    case configureSession = "configure_session"
    case configureTools = "configure_tools"
    case followUp = "follow_up"
    case steer
    case uploadAttachment = "upload_attachment"
    case respond
    case cancel
    case resume
    case contextBuilder = "context_builder"
    case registerNotifications = "register_notifications"
}

public struct RemoteContextBuilderResult: Codable, Sendable, Equatable {
    public let tabID: String
    public let status: String
    public let prompt: String
    public let fileCount: Int
    public let totalTokens: Int
    public let responseType: String?
    public let plan: String?
    public let review: String?
    public let followUpHint: String?

    public init(
        tabID: String,
        status: String,
        prompt: String,
        fileCount: Int,
        totalTokens: Int,
        responseType: String? = nil,
        plan: String? = nil,
        review: String? = nil,
        followUpHint: String? = nil
    ) {
        self.tabID = tabID
        self.status = status
        self.prompt = prompt
        self.fileCount = fileCount
        self.totalTokens = totalTokens
        self.responseType = responseType
        self.plan = plan
        self.review = review
        self.followUpHint = followUpHint
    }
}

/// A desktop command. `secret` is intentionally accepted only as a transient
/// request field; it is never copied into a response, snapshot, event, or
/// persisted credential.
public enum RemoteAttachmentLimits {
    public static let maxCount = 10
    public static let maxFileBytes = 20 * 1024 * 1024
    public static let maxTotalBytes = 50 * 1024 * 1024
    // Iroh wraps the command in two additional JSON envelopes. Leave room for
    // each base64 expansion and JSON escaping, including slash-heavy input.
    public static let maxChunkBytes = 192 * 1024
}

public struct RemoteAttachmentChunk: Codable, Sendable, Equatable {
    public let submissionID: UUID
    public let attachmentID: UUID
    public let fileName: String
    public let fileSize: Int
    public let offset: Int
    public let bytes: Data

    public init(submissionID: UUID, attachmentID: UUID, fileName: String, fileSize: Int, offset: Int, bytes: Data) {
        self.submissionID = submissionID
        self.attachmentID = attachmentID
        self.fileName = fileName
        self.fileSize = fileSize
        self.offset = offset
        self.bytes = bytes
    }
}

public struct RemoteTranscriptAttachment: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let isImage: Bool

    public init(id: UUID, name: String, isImage: Bool) {
        self.id = id
        self.name = name
        self.isImage = isImage
    }
}

public struct RemoteCommandRequest: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let commandID: UUID
    public let operation: RemoteCommandOperation
    public let workspaceID: String?
    public let sessionID: UUID?
    public let interactionID: UUID?
    public let message: String?
    public let decision: String?
    public let answers: [String: [String]]
    public let secret: String?
    public let questionAnswers: [String: RemoteQuestionAnswer]?
    public let agentID: String?
    public let modelID: String?
    public let reasoningEffort: String?
    public let workflowID: String?
    public let interviewFirst: Bool?
    public let contextBuilderResponseType: String?
    public let contextBuilderExportResponse: Bool?
    public let notificationRegistration: RemoteNotificationRegistration?
    public let toolMutation: RemoteToolMutation?
    public let attachmentIDs: [UUID]?
    public let attachmentChunk: RemoteAttachmentChunk?

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        commandID: UUID = UUID(),
        operation: RemoteCommandOperation,
        workspaceID: String? = nil,
        sessionID: UUID? = nil,
        interactionID: UUID? = nil,
        message: String? = nil,
        decision: String? = nil,
        answers: [String: [String]] = [:],
        secret: String? = nil,
        questionAnswers: [String: RemoteQuestionAnswer]? = nil,
        agentID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        workflowID: String? = nil,
        interviewFirst: Bool? = nil,
        contextBuilderResponseType: String? = nil,
        contextBuilderExportResponse: Bool? = nil,
        notificationRegistration: RemoteNotificationRegistration? = nil,
        toolMutation: RemoteToolMutation? = nil,
        attachmentIDs: [UUID]? = nil,
        attachmentChunk: RemoteAttachmentChunk? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.commandID = commandID
        self.operation = operation
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        self.interactionID = interactionID
        self.message = message
        self.decision = decision
        self.answers = answers
        self.secret = secret
        self.questionAnswers = questionAnswers
        self.agentID = agentID
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.workflowID = workflowID
        self.interviewFirst = interviewFirst
        self.contextBuilderResponseType = contextBuilderResponseType
        self.contextBuilderExportResponse = contextBuilderExportResponse
        self.notificationRegistration = notificationRegistration
        self.toolMutation = toolMutation
        self.attachmentIDs = attachmentIDs
        self.attachmentChunk = attachmentChunk
    }
}

public struct RemoteCommandResponse: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let commandID: UUID
    public let accepted: Bool
    public let workspaceID: String?
    public let sessionID: UUID?
    public let runState: RemoteRunState?
    public let message: String?
    public let eventCursor: UInt64?
    public let contextBuilderResult: RemoteContextBuilderResult?
    public let resolvedSelection: RemoteAgentSelection?
    public let resolvedToolCatalog: RemoteToolCatalog?

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        commandID: UUID,
        accepted: Bool,
        workspaceID: String? = nil,
        sessionID: UUID? = nil,
        runState: RemoteRunState? = nil,
        message: String? = nil,
        eventCursor: UInt64? = nil,
        contextBuilderResult: RemoteContextBuilderResult? = nil,
        resolvedSelection: RemoteAgentSelection? = nil,
        resolvedToolCatalog: RemoteToolCatalog? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.commandID = commandID
        self.accepted = accepted
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        self.runState = runState
        self.message = message
        self.eventCursor = eventCursor
        self.contextBuilderResult = contextBuilderResult
        self.resolvedSelection = resolvedSelection
        self.resolvedToolCatalog = resolvedToolCatalog
    }
}

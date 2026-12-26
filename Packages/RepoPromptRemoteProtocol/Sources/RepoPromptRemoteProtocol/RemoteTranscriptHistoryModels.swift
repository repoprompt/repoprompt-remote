import Foundation

public enum RemoteTranscriptItemKind: String, Codable, Sendable {
    case request
    case activity
    case conclusion
    case summary
}

/// Additive semantic classification for narrative-first transcript presentation.
/// `RemoteTranscriptItemKind` remains unchanged for protocol v1 clients.
public enum RemoteTranscriptSemanticKind: String, Codable, Sendable {
    case userRequest = "user_request"
    case assistantPreamble = "assistant_preamble"
    case assistantAnswer = "assistant_answer"
    case compactActivity = "compact_activity"
    case error
    case permission
    case question
    case approval
    case summary
}

/// A sanitized transcript row. Tool arguments/results and reasoning are not
/// included in the default projection; a later explicit detail request can
/// add those fields without changing the fleet snapshot contract.
public struct RemoteTranscriptItem: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let turnID: UUID
    public let timestamp: Date
    public let sequenceIndex: Int
    public let kind: RemoteTranscriptItemKind
    public let semanticKind: RemoteTranscriptSemanticKind?
    public let role: String
    public let text: String?
    public let toolName: String?
    public let toolStatus: String?
    public let summaryOnly: Bool
    public let detailAvailable: Bool
    public let detailText: String?
    public let detail: RemoteTranscriptDetail?
    public let attachments: [RemoteTranscriptAttachment]?
    public let diffSummary: RemoteTranscriptDiffSummary?

    public init(
        id: UUID,
        turnID: UUID,
        timestamp: Date,
        sequenceIndex: Int,
        kind: RemoteTranscriptItemKind,
        semanticKind: RemoteTranscriptSemanticKind? = nil,
        role: String,
        text: String? = nil,
        toolName: String? = nil,
        toolStatus: String? = nil,
        summaryOnly: Bool = false,
        detailAvailable: Bool = false,
        detailText: String? = nil,
        detail: RemoteTranscriptDetail? = nil,
        attachments: [RemoteTranscriptAttachment]? = nil,
        diffSummary: RemoteTranscriptDiffSummary? = nil
    ) {
        self.id = id
        self.turnID = turnID
        self.timestamp = timestamp
        self.sequenceIndex = sequenceIndex
        self.kind = kind
        self.semanticKind = semanticKind
        self.role = role
        self.text = text
        self.toolName = toolName
        self.toolStatus = toolStatus
        self.summaryOnly = summaryOnly
        self.detailAvailable = detailAvailable
        self.detailText = detailText
        self.detail = detail
        self.attachments = attachments
        self.diffSummary = diffSummary
    }
}

public struct RemoteRecordedQuestionExchange: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable {
        case answered
        case skipped
        case timedOut = "timed_out"
    }

    public struct Question: Codable, Sendable, Equatable {
        public let header: String?
        public let prompt: String
        public let answer: String?
        public let skipped: Bool

        public init(header: String? = nil, prompt: String, answer: String? = nil, skipped: Bool = false) {
            self.header = header
            self.prompt = prompt
            self.answer = answer
            self.skipped = skipped
        }
    }

    public let title: String?
    public let questions: [Question]
    public let outcome: Outcome

    public init(title: String? = nil, questions: [Question], outcome: Outcome) {
        self.title = title
        self.questions = questions
        self.outcome = outcome
    }
}

public struct RemoteTranscriptDiffSummary: Codable, Sendable, Equatable {
    public let fileCount: Int
    public let singleFilePath: String?
    public let additions: Int?
    public let deletions: Int?
    public let isTruncated: Bool

    public init(
        fileCount: Int,
        singleFilePath: String? = nil,
        additions: Int? = nil,
        deletions: Int? = nil,
        isTruncated: Bool = false
    ) {
        self.fileCount = fileCount
        self.singleFilePath = singleFilePath
        self.additions = additions
        self.deletions = deletions
        self.isTruncated = isTruncated
    }
}

public struct RemoteTranscriptDiffPreview: Codable, Sendable, Equatable {
    public struct File: Codable, Sendable, Equatable {
        public let path: String
        public let additions: Int?
        public let deletions: Int?
        public let patch: String?

        public init(path: String, additions: Int? = nil, deletions: Int? = nil, patch: String? = nil) {
            self.path = path
            self.additions = additions
            self.deletions = deletions
            self.patch = patch
        }
    }

    public let files: [File]
    public let isTruncated: Bool

    public init(files: [File], isTruncated: Bool = false) {
        self.files = files
        self.isTruncated = isTruncated
    }
}

public struct RemoteTranscriptDetail: Codable, Sendable, Equatable {
    public let argumentsJSON: String?
    public let resultJSON: String?
    public let reasoning: String?
    public let keyPaths: [String]
    public let processID: String?
    public let exitCode: Int?
    public let summaryText: String?
    public let toolIsError: Bool?
    public let questionExchange: RemoteRecordedQuestionExchange?
    public let diffPreview: RemoteTranscriptDiffPreview?

    public init(
        argumentsJSON: String? = nil,
        resultJSON: String? = nil,
        reasoning: String? = nil,
        keyPaths: [String] = [],
        processID: String? = nil,
        exitCode: Int? = nil,
        summaryText: String? = nil,
        toolIsError: Bool? = nil,
        questionExchange: RemoteRecordedQuestionExchange? = nil,
        diffPreview: RemoteTranscriptDiffPreview? = nil
    ) {
        self.argumentsJSON = argumentsJSON
        self.resultJSON = resultJSON
        self.reasoning = reasoning
        self.keyPaths = keyPaths
        self.processID = processID
        self.exitCode = exitCode
        self.summaryText = summaryText
        self.toolIsError = toolIsError
        self.questionExchange = questionExchange
        self.diffPreview = diffPreview
    }
}

/// Stable total-order position used by opt-in recent-first transcript paging.
public struct RemoteTranscriptCursor: Codable, Sendable, Equatable, Hashable, Comparable {
    public let sequenceIndex: Int
    public let timestamp: Date
    public let itemID: UUID

    public init(sequenceIndex: Int, timestamp: Date, itemID: UUID) {
        self.sequenceIndex = sequenceIndex
        self.timestamp = timestamp
        self.itemID = itemID
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.sequenceIndex != rhs.sequenceIndex {
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
        if lhs.timestamp != rhs.timestamp {
            return lhs.timestamp < rhs.timestamp
        }
        return lhs.itemID.uuidString < rhs.itemID.uuidString
    }
}

public enum RemoteTranscriptPagingMode: String, Codable, Sendable {
    case legacyForward = "legacy_forward"
    case recentBackward = "recent_backward"
}

public struct RemoteChatConfiguration: Codable, Sendable, Equatable {
    public let selection: RemoteAgentSelection
    public let controls: RemoteSessionConfigurationControls?

    public init(selection: RemoteAgentSelection, controls: RemoteSessionConfigurationControls? = nil) {
        self.selection = selection
        self.controls = controls
    }
}

public struct RemoteTranscriptPage: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let sessionID: UUID
    public let items: [RemoteTranscriptItem]
    public let nextSequenceIndex: Int?
    public let hasMore: Bool
    public let eventCursor: UInt64
    public let pagingMode: RemoteTranscriptPagingMode?
    public let olderCursor: RemoteTranscriptCursor?
    public let hasOlder: Bool?
    public let transcriptRevision: UInt64?
    /// Matches the snapshot epoch for `transcriptRevision`. Absent on legacy CE.
    public let transcriptRevisionEpoch: UUID?
    public let chatConfiguration: RemoteChatConfiguration?

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        sessionID: UUID,
        items: [RemoteTranscriptItem],
        nextSequenceIndex: Int? = nil,
        hasMore: Bool = false,
        eventCursor: UInt64 = 0,
        pagingMode: RemoteTranscriptPagingMode? = nil,
        olderCursor: RemoteTranscriptCursor? = nil,
        hasOlder: Bool? = nil,
        transcriptRevision: UInt64? = nil,
        transcriptRevisionEpoch: UUID? = nil,
        chatConfiguration: RemoteChatConfiguration? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.sessionID = sessionID
        self.items = items
        self.nextSequenceIndex = nextSequenceIndex
        self.hasMore = hasMore
        self.eventCursor = eventCursor
        self.pagingMode = pagingMode
        self.olderCursor = olderCursor
        self.hasOlder = hasOlder
        self.transcriptRevision = transcriptRevision
        self.transcriptRevisionEpoch = transcriptRevisionEpoch
        self.chatConfiguration = chatConfiguration
    }
}

public struct RemoteHistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let workspaceID: String
    public let sessionName: String
    public let lastActivityAt: Date
    public let preview: String?
    public let turnCount: Int
    public let runState: RemoteRunState

    public init(
        id: UUID,
        workspaceID: String,
        sessionName: String,
        lastActivityAt: Date,
        preview: String? = nil,
        turnCount: Int = 0,
        runState: RemoteRunState = .idle
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.sessionName = sessionName
        self.lastActivityAt = lastActivityAt
        self.preview = preview
        self.turnCount = turnCount
        self.runState = runState
    }
}

/// Stable position in workspace history, ordered by activity time with a UUID tie-breaker.
public struct RemoteHistoryCursor: Codable, Sendable, Equatable, Comparable {
    public let lastActivityAt: Date
    public let sessionID: UUID

    public init(lastActivityAt: Date, sessionID: UUID) {
        self.lastActivityAt = lastActivityAt
        self.sessionID = sessionID
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt < rhs.lastActivityAt }
        return lhs.sessionID.uuidString < rhs.sessionID.uuidString
    }
}

public struct RemoteHistoryPage: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let entries: [RemoteHistoryEntry]
    public let hasMore: Bool
    /// Echoed by a desktop that applied the requested workspace scope.
    public let workspaceID: UUID?
    public let olderCursor: RemoteHistoryCursor?

    public init(
        protocolVersion: Int = RemoteProtocol.currentVersion,
        entries: [RemoteHistoryEntry],
        hasMore: Bool = false,
        workspaceID: UUID? = nil,
        olderCursor: RemoteHistoryCursor? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.entries = entries
        self.hasMore = hasMore
        self.workspaceID = workspaceID
        self.olderCursor = olderCursor
    }
}

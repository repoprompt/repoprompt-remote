import Foundation

public enum RemoteInteractionKind: String, Codable, Sendable {
    case question
    case approval
    case secretInput = "secret_input"
}

public struct RemoteQuestionnaire: Codable, Sendable, Equatable {
    public let context: String?
    public let questions: [RemoteQuestionField]

    public init(context: String? = nil, questions: [RemoteQuestionField]) {
        self.context = context
        self.questions = questions
    }
}

public struct RemoteQuestionField: Codable, Sendable, Equatable, Identifiable {
    public struct Option: Codable, Sendable, Equatable {
        public let label: String
        public let description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public let id: String
    public let header: String?
    public let prompt: String
    public let context: String?
    public let options: [Option]
    public let isSecret: Bool
    public let allowsMultiple: Bool
    public let allowsCustom: Bool
    public let allowsNote: Bool
    public let allowsSkip: Bool

    public init(
        id: String, header: String? = nil, prompt: String, context: String? = nil,
        options: [Option] = [], isSecret: Bool = false, allowsMultiple: Bool = false,
        allowsCustom: Bool = false, allowsNote: Bool = false, allowsSkip: Bool = false
    ) {
        self.id = id
        self.header = header
        self.prompt = prompt
        self.context = context
        self.options = options
        self.isSecret = isSecret
        self.allowsMultiple = allowsMultiple
        self.allowsCustom = allowsCustom
        self.allowsNote = allowsNote
        self.allowsSkip = allowsSkip
    }

    public func accepts(_ answer: RemoteQuestionAnswer) -> Bool {
        let indices = answer.selectedOptionIndices
        let hasText = answer.normalizedText != nil
        if answer.skipped {
            return allowsSkip && indices.isEmpty && !hasText
        }
        return Set(indices).count == indices.count
            && indices.allSatisfy(options.indices.contains)
            && (allowsMultiple || indices.count <= 1)
            && (!hasText || allowsCustom)
            && (indices.isEmpty || !hasText || allowsMultiple || allowsNote)
            && (!indices.isEmpty || hasText)
    }
}

/// Transient response data, including masked entries when the pending field is secret.
/// These values belong only to the respond command and must never be recorded.
public struct RemoteQuestionAnswer: Codable, Sendable, Equatable {
    public let selectedOptionIndices: [Int]
    public let text: String?
    public let skipped: Bool

    public init(selectedOptionIndices: [Int] = [], text: String? = nil, skipped: Bool = false) {
        self.selectedOptionIndices = selectedOptionIndices
        self.text = text
        self.skipped = skipped
    }

    public var normalizedText: String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// A pending interaction deliberately contains no answer value. Secret answers are
/// submitted as one-shot commands and are never part of snapshots, history, or events.
public struct RemoteInteractionSummary: Codable, Sendable, Equatable {
    private static let legacyMultipartReason = "Answer this multi-part request on your Mac."

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, prompt, requiresSecureEntry, createdAt, questionnaire
        case wireResponseUnavailableReason = "responseUnavailableReason"
    }

    public let id: String
    public let kind: RemoteInteractionKind
    public let title: String?
    public let prompt: String?
    public let requiresSecureEntry: Bool
    private let wireResponseUnavailableReason: String?
    public let createdAt: Date
    public let questionnaire: RemoteQuestionnaire?

    public var responseUnavailableReason: String? {
        // Questionnaire-aware clients can respond to multipart prompts. Older clients
        // read the wire reason and keep their single-answer form disabled.
        if (questionnaire?.questions.count ?? 0) > 1, wireResponseUnavailableReason == Self.legacyMultipartReason {
            return nil
        }
        return wireResponseUnavailableReason
    }

    public init(
        id: String,
        kind: RemoteInteractionKind,
        title: String? = nil,
        prompt: String? = nil,
        requiresSecureEntry: Bool = false,
        responseUnavailableReason: String? = nil,
        createdAt: Date = Date(),
        questionnaire: RemoteQuestionnaire? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.prompt = prompt
        self.requiresSecureEntry = requiresSecureEntry
        self.wireResponseUnavailableReason = responseUnavailableReason
            ?? ((questionnaire?.questions.count ?? 0) > 1 ? Self.legacyMultipartReason : nil)
        self.createdAt = createdAt
        self.questionnaire = questionnaire
    }
}

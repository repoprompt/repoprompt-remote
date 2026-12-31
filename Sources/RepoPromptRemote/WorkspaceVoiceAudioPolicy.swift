import Foundation
import RepoPromptRemoteProtocol

/// Only act on a complete caller turn and a successful, drained audio reply to that turn.
/// Transcript polling and `response.done` alone are not playout signals.
struct WorkspaceVoiceHandoff {
    private var itemID: String?
    private var deadline: ContinuousClock.Instant?
    private var matchesCommand = false
    private var responseID: String?
    private var completed = false
    private var drained = false
    private var talking = false

    enum Action: Equatable { case none, cancelTail, pauseAfterTail }

    mutating func receive(_ data: Data, now: ContinuousClock.Instant) -> Action {
        guard data.count <= 64 * 1024, let event = try? JSONDecoder().decode(Event.self, from: data) else { return .none }
        switch event.type {
        case "input_audio_buffer.speech_started":
            self = Self(talking: true)
            return .cancelTail
        case "input_audio_buffer.speech_stopped":
            guard talking, let item = event.item_id else { return .none }
            self = Self(itemID: item, deadline: now + .seconds(20))
        case "conversation.item.input_audio_transcription.completed":
            guard let itemID, event.item_id == itemID else { return .none }
            matchesCommand = Self.isCommand(event.transcript ?? "")
        case "output_audio_buffer.started":
            guard itemID != nil, let id = event.response_id else { return .cancelTail }
            if responseID != nil, responseID != id {
                self = Self()
            } else {
                responseID = id
            }
            return .cancelTail
        case "response.done":
            guard let responseID, event.response?.id == responseID else { return .none }
            guard event.response?.status == "completed" else {
                self = Self()
                return .cancelTail
            }
            completed = true
        case "output_audio_buffer.stopped":
            guard let responseID, event.response_id == responseID else { return .none }
            drained = true
        case "output_audio_buffer.cleared":
            self = Self()
            return .cancelTail
        default:
            return .none
        }
        guard matchesCommand, completed, drained, let deadline, now < deadline else { return .none }
        self = Self()
        return .pauseAfterTail
    }

    static func isCommand(_ text: String) -> Bool {
        // Deliberately not a substring match or a model-directed action. Reject quotation,
        // question punctuation, negation, and additional sentences by matching whole turns.
        let words = text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return [
            "go work on that and let me know", "go work on it and let me know",
            "go work on that and let me know when you're done", "go work on that and let me know when you’re done",
            "work on that and let me know", "go ahead and let me know when you're done",
            "go ahead and let me know when you’re done",
        ].contains(words)
    }

    private struct Event: Decodable {
        struct Response: Decodable {
            let id: String
            let status: String
        }
        let type: String
        let item_id: String?
        let response_id: String?
        let transcript: String?
        let response: Response?
    }
}

/// Observe only the exact workspace/chat reported by this voice call. Never speak agent
/// transcript, question text, names, or secrets. An already-terminal snapshot isn't news.
struct WorkspaceVoiceUpdates {
    enum Notice: Equatable {
        case input, review, completed, failed

        var speech: String {
            switch self {
            case .input: "Your chat needs input."
            case .review: "Your chat needs review."
            case .completed: "Your chat finished."
            case .failed: "Your chat hit an error."
            }
        }
    }

    struct Observation: Equatable {
        let chatID: UUID
        let state: RemoteRunState
        let interactionID: String?
        let interactionKind: RemoteInteractionKind?
    }

    private var previous: Observation?

    mutating func observe(_ observation: Observation?) -> Notice? {
        let old = previous
        previous = observation
        guard let old, let observation, old.chatID == observation.chatID else { return nil }
        if let id = observation.interactionID, old.interactionID != id {
            return observation.interactionKind == .question ? .input : .review
        }
        guard observation.interactionID == nil, old.state != observation.state,
              [.opening, .working, .waitingForInput, .blocked].contains(old.state) else { return nil }
        switch observation.state {
        case .completed: return .completed
        case .failed: return .failed
        default: return nil
        }
    }
}

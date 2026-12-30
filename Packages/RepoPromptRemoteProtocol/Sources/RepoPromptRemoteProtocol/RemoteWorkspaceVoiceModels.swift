import Foundation

/// Legacy per-call presets retained to decode requests from older phones.
public enum RemoteWorkspaceVoicePreset: String, CaseIterable, Codable, Sendable {
    case arbor, aube, breeze, bubbie, cove, ember, haetsal, hanul, himari, juniper, leher, maple
    case miko, neer, porto, rindo, rio, rivage, selva, sol, sonna, spruce, tinta, vale, viola

    public var displayName: String {
        rawValue.capitalized
    }
}

/// Signaling and a short-lived control lease for one workspace. Media travels over WebRTC.
public struct RemoteWorkspaceVoiceRequest: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case start
        case status
        case end
        case recovery
        case resume
        case dismissRecovery
    }

    public let action: Action
    public let callID: UUID
    public let workspaceID: UUID
    public let offerSDP: String?
    public let voice: RemoteWorkspaceVoicePreset?
    public let clientInstanceID: UUID?
    public let recoveryID: UUID?
    public let saveForRecovery: Bool?

    public var opensAudio: Bool { action == .start || action == .resume }
    public var requiresVoiceConsent: Bool { opensAudio || action == .recovery }

    public init(
        action: Action, callID: UUID, workspaceID: UUID, offerSDP: String? = nil,
        voice: RemoteWorkspaceVoicePreset? = nil, clientInstanceID: UUID? = nil,
        recoveryID: UUID? = nil, saveForRecovery: Bool? = nil
    ) {
        self.action = action
        self.callID = callID
        self.workspaceID = workspaceID
        self.offerSDP = offerSDP
        self.voice = voice
        self.clientInstanceID = clientInstanceID
        self.recoveryID = recoveryID
        self.saveForRecovery = saveForRecovery
    }

    public var isValid: Bool {
        if opensAudio {
            guard let offerSDP, offerSDP.hasPrefix("v=0"), offerSDP.utf8.count <= 64 * 1024 else { return false }
            if action == .start {
                return recoveryID == nil && (saveForRecovery != true || clientInstanceID != nil)
            }
            return voice == nil && clientInstanceID != nil && recoveryID != nil
                && recoveryID != callID && saveForRecovery == nil
        }
        guard offerSDP == nil, voice == nil, recoveryID == nil, saveForRecovery == nil else { return false }
        return action == .recovery ? clientInstanceID != nil : clientInstanceID == nil
    }
}

public struct RemoteWorkspaceVoiceLine: Codable, Sendable, Equatable, Identifiable {
    public enum Speaker: String, Codable, Sendable {
        case user
        case assistant
    }

    public let id: UUID
    public let speaker: Speaker
    public let text: String

    public init(id: UUID = UUID(), speaker: Speaker, text: String) {
        self.id = id
        self.speaker = speaker
        self.text = text
    }
}

public enum RemoteWorkspaceVoiceActivity: String, Codable, Sendable {
    case listening
    case thinking
    case speaking
    case findingChats
    case readingChat
    case checkingFiles
    case startingChat
    case sendingMessage
    case checkingSettings
    case changingSettings

    public var displayLabel: String {
        switch self {
        case .listening: "Listening"
        case .thinking: "Thinking…"
        case .speaking: "Speaking"
        case .findingChats: "Finding chats…"
        case .readingChat: "Reading the chat…"
        case .checkingFiles: "Checking workspace files…"
        case .startingChat: "Starting the chat…"
        case .sendingMessage: "Sending the instruction…"
        case .checkingSettings: "Checking available settings…"
        case .changingSettings: "Changing settings…"
        }
    }
}

/// Metadata only. Conversation text never crosses the discovery RPC.
public struct RemoteWorkspaceVoiceRecovery: Codable, Sendable, Equatable {
    public let id: UUID
    public let updatedAt: Date

    public init(id: UUID, updatedAt: Date) {
        self.id = id
        self.updatedAt = updatedAt
    }
}

public struct RemoteWorkspaceVoiceStatus: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        case connecting
        case ready
        case ended
        case failed
    }

    public let callID: UUID
    public let workspaceID: UUID
    public let phase: Phase
    public let answerSDP: String?
    public let lines: [RemoteWorkspaceVoiceLine]
    public let message: String?
    public let activity: RemoteWorkspaceVoiceActivity?
    public let workingChatID: UUID?
    public let recovery: RemoteWorkspaceVoiceRecovery?

    public init(
        callID: UUID,
        workspaceID: UUID,
        phase: Phase,
        answerSDP: String? = nil,
        lines: [RemoteWorkspaceVoiceLine] = [],
        message: String? = nil,
        activity: RemoteWorkspaceVoiceActivity? = nil,
        workingChatID: UUID? = nil,
        recovery: RemoteWorkspaceVoiceRecovery? = nil
    ) {
        self.callID = callID
        self.workspaceID = workspaceID
        self.phase = phase
        self.answerSDP = answerSDP
        self.lines = lines
        self.message = message
        self.activity = activity
        self.workingChatID = workingChatID
        self.recovery = recovery
    }
}

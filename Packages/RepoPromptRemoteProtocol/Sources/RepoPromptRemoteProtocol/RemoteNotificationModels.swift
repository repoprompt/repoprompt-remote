import Foundation

public enum RemoteNotificationPlatform: String, Codable, Sendable {
    case apns
    case fcm
}

public struct RemoteNotificationRegistration: Codable, Sendable, Equatable {
    public let platform: RemoteNotificationPlatform
    public let deviceToken: String
    public let relayURL: String?

    public init(platform: RemoteNotificationPlatform, deviceToken: String, relayURL: String? = nil) {
        self.platform = platform
        self.deviceToken = deviceToken
        self.relayURL = relayURL
    }
}

public enum RemoteNotificationCategory: String, Codable, Sendable {
    case agentNeedsInput = "agent_needs_input"
    case approvalRequired = "approval_required"
    case completed
    case failed
}

public struct RemoteNotificationPayload: Codable, Sendable, Equatable {
    public let category: RemoteNotificationCategory
    public let desktopInstanceID: String
    public let sessionID: UUID?
    public let createdAt: Date
    public let title: String
    public let body: String

    public init(
        category: RemoteNotificationCategory,
        desktopInstanceID: String,
        sessionID: UUID? = nil,
        createdAt: Date = Date(),
        title: String,
        body: String
    ) {
        self.category = category
        self.desktopInstanceID = desktopInstanceID
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.title = title
        self.body = body
    }
}

public struct RemoteNotificationEnvelope: Codable, Sendable, Equatable {
    public let version: Int
    public let envelopeID: UUID
    public let desktopInstanceID: String
    public let deviceID: String
    public let category: RemoteNotificationCategory
    public let sessionID: UUID?
    public let createdAt: Date
    public let nonce: String
    public let ciphertext: String
    public let authenticationTag: String

    public init(
        version: Int = 1,
        envelopeID: UUID = UUID(),
        desktopInstanceID: String,
        deviceID: String,
        category: RemoteNotificationCategory,
        sessionID: UUID? = nil,
        createdAt: Date = Date(),
        nonce: String,
        ciphertext: String,
        authenticationTag: String
    ) {
        self.version = version
        self.envelopeID = envelopeID
        self.desktopInstanceID = desktopInstanceID
        self.deviceID = deviceID
        self.category = category
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.nonce = nonce
        self.ciphertext = ciphertext
        self.authenticationTag = authenticationTag
    }
}

import Foundation
import Observation
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol

@MainActor @Observable
final class RemoteNotificationManager {
    struct Callbacks {
        let storedCredential: @MainActor () -> StoredRemoteCredential?
        let isConnected: @MainActor () -> Bool
        let hasGateway: @MainActor () -> Bool
        let registerDeviceToken: @MainActor (RemoteNotificationRegistration) -> Void
        let refreshDiagnosticsIfSettingsOpen: @MainActor () -> Void
        let startConnectionRecovery: @MainActor () -> Void
        let presentError: @MainActor (String) -> Void
    }

    private static let notificationRelayURLKey = "RepoPromptRemote.notificationRelayURL"

    private(set) var notificationStatus: String = "Not configured"
    private(set) var pendingSessionID: UUID?
    var notificationRelayURL: String {
        didSet {
            guard oldValue != notificationRelayURL else { return }
            defaults?.set(notificationRelayURL, forKey: Self.notificationRelayURLKey)
        }
    }

    @ObservationIgnored private(set) var pendingNotificationDeviceToken: String?
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private weak var bridge: RemoteNotificationBridge?
    @ObservationIgnored private var bridgeAttachmentID: UUID?
    @ObservationIgnored private var callbacks: Callbacks?

    init(
        defaults: UserDefaults? = .standard,
        bridge: RemoteNotificationBridge? = nil
    ) {
        self.defaults = defaults
        self.bridge = bridge ?? .shared
        notificationRelayURL = defaults?.string(forKey: Self.notificationRelayURLKey) ?? ""
    }

    deinit {
        if let bridge, let attachmentID = bridgeAttachmentID {
            Task { @MainActor in
                bridge.detach(id: attachmentID)
            }
        }
    }

    /// Configures callbacks and attaches to the buffered `RemoteNotificationBridge`,
    /// flushing any cold-launch APNs token, notification payload, or registration error.
    func attach(callbacks: Callbacks) {
        self.callbacks = callbacks
        guard let bridge else { return }
        if let existing = bridgeAttachmentID {
            bridge.detach(id: existing)
        }
        bridgeAttachmentID = bridge.attach(
            onDeviceToken: { [weak self] token in
                self?.handleDeviceToken(token)
            },
            onReceivedNotification: { [weak self] userInfo in
                self?.handleRemoteNotification(userInfo)
            },
            onRegistrationError: { [weak self] message in
                guard let self else { return }
                self.setNotificationStatus("Not configured")
                self.callbacks?.presentError(message)
            }
        )
    }

    func enableNotifications() {
        setNotificationStatus("Requesting permission…")
        Task { [weak self] in
            let granted = await RemoteNotificationDelegate.requestAuthorizationAndRegister()
            guard let self else { return }
            if !granted {
                setNotificationStatus("Notification permission is unavailable.")
            } else if pendingNotificationDeviceToken == nil {
                setNotificationStatus("Waiting for Apple notification registration…")
            }
        }
    }

    func setPendingSessionID(_ sessionID: UUID?) {
        if pendingSessionID != sessionID {
            pendingSessionID = sessionID
        }
    }

    func clearPendingSessionIfContained(in sessionIDs: Set<UUID>) {
        if let pendingSessionID, sessionIDs.contains(pendingSessionID) {
            self.pendingSessionID = nil
        }
    }

    func consumePendingSessionID() -> UUID? {
        defer { if pendingSessionID != nil { pendingSessionID = nil } }
        return pendingSessionID
    }

    func updateStatusFromDiagnostics(_ diagnostics: RemoteDiagnostics) {
        let next = diagnostics.notificationRegistration
            ? (diagnostics.notificationRelayConfigured ? "Configured" : "Registered; relay URL missing")
            : "Not configured"
        setNotificationStatus(next)
    }

    func recordRegistrationAccepted(relayURLConfigured: Bool) {
        setNotificationStatus("Registered; relay URL \(relayURLConfigured ? "configured" : "not configured")")
    }

    func handleDeviceToken(_ token: String) {
        pendingNotificationDeviceToken = token
        setNotificationStatus("Registering with paired Mac…")
        registerPendingNotificationIfPossible()
    }

    func registerPendingNotificationIfPossible() {
        guard let token = pendingNotificationDeviceToken,
              callbacks?.storedCredential() != nil,
              callbacks?.hasGateway() == true
        else { return }
        let relayURL = notificationRelayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        callbacks?.registerDeviceToken(
            RemoteNotificationRegistration(
                platform: .apns,
                deviceToken: token,
                relayURL: relayURL.isEmpty ? nil : relayURL
            )
        )
    }

    /// Strict notification handling: requires a paired credential and a valid
    /// authenticated `remoteEnvelope`. Never falls back to cleartext `userInfo`,
    /// and never overwrites `pendingSessionID` with `nil`.
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) {
        guard let stored = callbacks?.storedCredential(),
              let envelope = notificationEnvelope(from: userInfo)
        else {
            setNotificationStatus("Received an invalid notification envelope.")
            return
        }

        let payload: RemoteNotificationPayload
        do {
            payload = try RemoteNotificationCrypto.open(
                envelope,
                credential: stored.credential,
                expectedDesktopInstanceID: stored.desktopInstanceID,
                expectedDeviceID: stored.deviceID
            )
        } catch {
            setNotificationStatus("Received an invalid notification envelope.")
            return
        }

        if let sessionID = payload.sessionID {
            setPendingSessionID(sessionID)
        }
        let category = payload.category.rawValue
        setNotificationStatus("Received \(category.replacingOccurrences(of: "_", with: " ")) notification")

        if callbacks?.isConnected() == true {
            callbacks?.refreshDiagnosticsIfSettingsOpen()
        } else {
            callbacks?.startConnectionRecovery()
        }
    }

    func reset() {
        pendingNotificationDeviceToken = nil
        if pendingSessionID != nil { pendingSessionID = nil }
        setNotificationStatus("Not configured")
    }

    private func setNotificationStatus(_ next: String) {
        if notificationStatus != next { notificationStatus = next }
    }

    private func notificationEnvelope(from userInfo: [AnyHashable: Any]) -> RemoteNotificationEnvelope? {
        if let dictionary = userInfo["remoteEnvelope"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: dictionary),
           let envelope = decodeEnvelope(from: data)
        {
            return envelope
        }
        if let encoded = userInfo["remoteEnvelope"] as? String,
           let data = Data(base64Encoded: encoded),
           let envelope = decodeEnvelope(from: data)
        {
            return envelope
        }
        return nil
    }

    private func decodeEnvelope(from data: Data) -> RemoteNotificationEnvelope? {
        if let envelope = try? JSONDecoder().decode(RemoteNotificationEnvelope.self, from: data) {
            return envelope
        }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        return try? isoDecoder.decode(RemoteNotificationEnvelope.self, from: data)
    }
}

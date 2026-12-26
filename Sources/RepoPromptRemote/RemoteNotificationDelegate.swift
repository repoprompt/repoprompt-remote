import Foundation
import UIKit
import UserNotifications

/// Buffers cold-launch APNs tokens, notification payloads, and registration errors
/// until `RemoteNotificationManager` attaches, then delivers them immediately.
@MainActor
final class RemoteNotificationBridge {
    static let shared = RemoteNotificationBridge()

    private static let maxBufferedPayloads = 16

    private var pendingDeviceToken: String?
    private var pendingPayloads: [[AnyHashable: Any]] = []
    private var pendingRegistrationError: String?

    private var onDeviceToken: ((String) -> Void)?
    private var onReceivedNotification: (([AnyHashable: Any]) -> Void)?
    private var onRegistrationError: ((String) -> Void)?
    private var attachmentID: UUID?

    @discardableResult
    func attach(
        onDeviceToken: @escaping (String) -> Void,
        onReceivedNotification: @escaping ([AnyHashable: Any]) -> Void,
        onRegistrationError: @escaping (String) -> Void
    ) -> UUID {
        let id = UUID()
        self.onDeviceToken = onDeviceToken
        self.onReceivedNotification = onReceivedNotification
        self.onRegistrationError = onRegistrationError
        attachmentID = id
        flushPending()
        return id
    }

    func detach(id: UUID) {
        guard attachmentID == id else { return }
        attachmentID = nil
        onDeviceToken = nil
        onReceivedNotification = nil
        onRegistrationError = nil
    }

    func receiveDeviceToken(_ token: String) {
        if attachmentID != nil, let onDeviceToken {
            onDeviceToken(token)
        } else {
            pendingDeviceToken = token
        }
    }

    func receiveNotification(_ userInfo: [AnyHashable: Any]) {
        if attachmentID != nil, let onReceivedNotification {
            onReceivedNotification(userInfo)
        } else {
            pendingPayloads.append(userInfo)
            if pendingPayloads.count > Self.maxBufferedPayloads {
                pendingPayloads.removeFirst(pendingPayloads.count - Self.maxBufferedPayloads)
            }
        }
    }

    func receiveRegistrationError(_ message: String) {
        if attachmentID != nil, let onRegistrationError {
            onRegistrationError(message)
        } else {
            pendingRegistrationError = message
        }
    }

    private func flushPending() {
        if let token = pendingDeviceToken {
            pendingDeviceToken = nil
            onDeviceToken?(token)
        }
        if let error = pendingRegistrationError {
            pendingRegistrationError = nil
            onRegistrationError?(error)
        }
        if !pendingPayloads.isEmpty {
            let payloads = pendingPayloads
            pendingPayloads = []
            for payload in payloads {
                onReceivedNotification?(payload)
            }
        }
    }
}

final class RemoteNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let deviceTokenNotification = Notification.Name("RepoPromptRemote.deviceToken")
    static let receivedNotification = Notification.Name("RepoPromptRemote.receivedNotification")
    static let registrationErrorNotification = Notification.Name("RepoPromptRemote.registrationError")

    private let bridge: RemoteNotificationBridge

    override convenience init() {
        self.init(bridge: .shared)
    }

    init(bridge: RemoteNotificationBridge) {
        self.bridge = bridge
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        if let userInfo = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
            bridge.receiveNotification(userInfo)
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        bridge.receiveDeviceToken(token)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        bridge.receiveRegistrationError(error.localizedDescription)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        await MainActor.run {
            bridge.receiveNotification(userInfo)
        }
        return [.banner, .sound, .badge]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        await MainActor.run {
            bridge.receiveNotification(userInfo)
        }
    }

    static func requestAuthorizationAndRegister() async -> Bool {
        let center = UNUserNotificationCenter.current()
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            guard granted else { return false }
            await MainActor.run {
                UIApplication.shared.registerForRemoteNotifications()
            }
            return true
        } catch {
            return false
        }
    }
}

import Foundation
import RepoPromptRemoteProtocol

public final class RemoteNotificationRelayClient: Sendable {
    private static let redirectBlocker = RedirectBlockingDelegate()

    private let session: URLSession
    private let ownsSession: Bool

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
            ownsSession = false
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 10
            configuration.timeoutIntervalForResource = 15
            self.session = URLSession(
                configuration: configuration,
                delegate: Self.redirectBlocker,
                delegateQueue: nil
            )
            ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    public func deliver(
        to relayURL: URL,
        registration: RemoteNotificationRegistration,
        desktopInstanceID: String,
        deviceID: String,
        envelope: RemoteNotificationEnvelope,
        authToken: String? = nil
    ) async throws {
        guard Self.isAllowedRelayURL(relayURL) else { throw RelayError.insecureURL }
        let body = Delivery(
            platform: registration.platform, deviceToken: registration.deviceToken,
            desktopInstanceID: desktopInstanceID, deviceID: deviceID, envelope: envelope
        )
        var request = URLRequest(url: relayURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(body)
        let (_, response) = try await session.data(for: request, delegate: Self.redirectBlocker)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if (300 ..< 400).contains(status) {
            throw RelayError.redirectNotAllowed(status)
        }
        guard (200 ..< 300).contains(status) else { throw RelayError.http(status) }
    }

    private static func isAllowedRelayURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    public enum RelayError: LocalizedError, Equatable {
        case insecureURL
        case redirectNotAllowed(Int)
        case http(Int)

        public var errorDescription: String? {
            switch self {
            case .insecureURL:
                "Notification relay URL must use HTTPS (HTTP is allowed only for loopback development URLs)."
            case let .redirectNotAllowed(status):
                "Notification relay attempted an HTTP \(status) redirect, which is not permitted."
            case let .http(status):
                "Notification relay returned HTTP \(status)."
            }
        }
    }

    private final class RedirectBlockingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Never follow redirects so a 3xx response cannot downgrade HTTPS or pivot to internal hosts.
            completionHandler(nil)
        }
    }

    private struct Delivery: Encodable {
        let platform: RemoteNotificationPlatform
        let deviceToken: String
        let desktopInstanceID: String
        let deviceID: String
        let envelope: RemoteNotificationEnvelope
    }
}

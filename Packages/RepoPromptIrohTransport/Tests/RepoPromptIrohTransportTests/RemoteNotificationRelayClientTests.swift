import Foundation
import os
@testable import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import XCTest

final class RemoteNotificationRelayClientTests: XCTestCase {
    private static let envelope = try! RemoteNotificationCrypto.seal(
        RemoteNotificationPayload(
            category: .approvalRequired,
            desktopInstanceID: "desktop-1",
            sessionID: UUID(),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            title: "Approval needed",
            body: "Open RepoPrompt Remote."
        ),
        credential: "device-credential",
        desktopInstanceID: "desktop-1",
        deviceID: "device-1"
    )

    private static let registration = RemoteNotificationRegistration(
        platform: .apns,
        deviceToken: "apns-device-token"
    )

    override func tearDown() {
        StubRelayURLProtocol.reset()
        super.tearDown()
    }

    func testDeliverRejectsNonHTTPSNonLoopbackURLsWithoutNetworkRequest() async throws {
        let client = makeClient()
        let disallowedURLs = [
            URL(string: "http://relay.example/v1/notify")!,
            URL(string: "http://192.168.1.50:8080/v1/notify")!,
            URL(string: "ftp://relay.example/v1/notify")!
        ]

        for url in disallowedURLs {
            do {
                try await client.deliver(
                    to: url,
                    registration: Self.registration,
                    desktopInstanceID: "desktop-1",
                    deviceID: "device-1",
                    envelope: Self.envelope
                )
                XCTFail("Expected insecureURL error for \(url)")
            } catch let error as RemoteNotificationRelayClient.RelayError {
                XCTAssertEqual(error, .insecureURL)
            }
        }

        XCTAssertTrue(StubRelayURLProtocol.recordedURLs.isEmpty)
    }

    func testDeliverBlocksHTTP3xxRedirectsAndNeverRequestsRedirectTarget() async throws {
        let relayURL = URL(string: "https://relay.example/v1/notify")!
        let redirectTarget = URL(string: "http://169.254.169.254/latest/meta-data/")!

        StubRelayURLProtocol.handler = { request in
            if request.url == relayURL {
                let response = HTTPURLResponse(
                    url: relayURL,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": redirectTarget.absoluteString]
                )!
                return .redirect(response, URLRequest(url: redirectTarget))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return .response(response, Data())
        }

        let client = makeClient()
        do {
            try await client.deliver(
                to: relayURL,
                registration: Self.registration,
                desktopInstanceID: "desktop-1",
                deviceID: "device-1",
                envelope: Self.envelope
            )
            XCTFail("Expected redirect to be rejected")
        } catch let error as RemoteNotificationRelayClient.RelayError {
            XCTAssertEqual(error, .redirectNotAllowed(302))
        }

        // The redirect target must never have been requested.
        XCTAssertEqual(StubRelayURLProtocol.recordedURLs, [relayURL])
    }

    func testDeliverSucceedsForHTTPSAndLoopbackURLs() async throws {
        let urls = [
            URL(string: "https://relay.example/v1/notify")!,
            URL(string: "http://127.0.0.1:8787/v1/notify")!,
            URL(string: "http://localhost:8787/v1/notify")!
        ]

        StubRelayURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 202,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return .response(response, Data())
        }

        let client = makeClient()
        for url in urls {
            try await client.deliver(
                to: url,
                registration: Self.registration,
                desktopInstanceID: "desktop-1",
                deviceID: "device-1",
                envelope: Self.envelope
            )
        }

        XCTAssertEqual(StubRelayURLProtocol.recordedURLs, urls)
    }

    func testDeliverThrowsHTTPErrorOnServerFailure() async throws {
        let relayURL = URL(string: "https://relay.example/v1/notify")!
        StubRelayURLProtocol.handler = { _ in
            let response = HTTPURLResponse(
                url: relayURL,
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return .response(response, Data())
        }

        let client = makeClient()
        do {
            try await client.deliver(
                to: relayURL,
                registration: Self.registration,
                desktopInstanceID: "desktop-1",
                deviceID: "device-1",
                envelope: Self.envelope
            )
            XCTFail("Expected HTTP 503 error")
        } catch let error as RemoteNotificationRelayClient.RelayError {
            XCTAssertEqual(error, .http(503))
        }
    }

    func testDeliverSetsBearerAuthorizationHeaderOnlyWhenAuthTokenIsNonBlank() async throws {
        let relayURL = URL(string: "https://relay.example/v1/notify")!
        StubRelayURLProtocol.handler = { _ in
            let response = HTTPURLResponse(
                url: relayURL,
                statusCode: 202,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return .response(response, Data())
        }

        let client = makeClient()
        try await client.deliver(
            to: relayURL,
            registration: Self.registration,
            desktopInstanceID: "desktop-1",
            deviceID: "device-1",
            envelope: Self.envelope,
            authToken: "  secret-relay-token \n"
        )
        try await client.deliver(
            to: relayURL,
            registration: Self.registration,
            desktopInstanceID: "desktop-1",
            deviceID: "device-1",
            envelope: Self.envelope
        )
        try await client.deliver(
            to: relayURL,
            registration: Self.registration,
            desktopInstanceID: "desktop-1",
            deviceID: "device-1",
            envelope: Self.envelope,
            authToken: ""
        )
        try await client.deliver(
            to: relayURL,
            registration: Self.registration,
            desktopInstanceID: "desktop-1",
            deviceID: "device-1",
            envelope: Self.envelope,
            authToken: "   \t\n "
        )

        let requests = StubRelayURLProtocol.recordedRequests
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer secret-relay-token")
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(requests[2].value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(requests[3].value(forHTTPHeaderField: "Authorization"))
    }

    private func makeClient() -> RemoteNotificationRelayClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubRelayURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return RemoteNotificationRelayClient(session: session)
    }
}

private final class StubRelayURLProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case response(HTTPURLResponse, Data)
        case redirect(HTTPURLResponse, URLRequest)
    }

    private struct State: Sendable {
        var handler: (@Sendable (URLRequest) -> Action)?
        var recordedRequests: [URLRequest] = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var handler: (@Sendable (URLRequest) -> Action)? {
        get { state.withLock(\.handler) }
        set { state.withLock { $0.handler = newValue } }
    }

    static var recordedRequests: [URLRequest] {
        state.withLock(\.recordedRequests)
    }

    static var recordedURLs: [URL] {
        state.withLock { $0.recordedRequests.compactMap(\.url) }
    }

    static func reset() {
        state.withLock {
            $0.handler = nil
            $0.recordedRequests.removeAll()
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let action: Action? = Self.state.withLock { state in
            state.recordedRequests.append(request)
            return state.handler?(request)
        }
        guard let action else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch action {
        case let .response(response, data):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(response, newRequest):
            client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

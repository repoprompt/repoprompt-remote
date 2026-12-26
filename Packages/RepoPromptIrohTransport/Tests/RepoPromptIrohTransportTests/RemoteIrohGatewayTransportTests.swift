import Foundation
import os
@testable import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import XCTest

final class RemoteIrohGatewayTransportTests: XCTestCase {
    private let desktopID = "desktop-1"
    private let deviceID = "device-1"
    private let serverEndpointID = String(repeating: "a", count: 64)
    private let clientEndpointID = String(repeating: "b", count: 64)

    func testAuthenticateSetsSessionIDAndRefreshesServerAddress() async throws {
        let sessionID = UUID()
        let refreshedAddress = RemoteIrohEndpointAddress(
            endpointID: serverEndpointID,
            directAddresses: ["192.0.2.5:4433"],
            relayURL: "https://relay.example",
            transportAddressJSON: #"{"id":"\#(serverEndpointID)","addrs":[]}"#
        )
        let observedRPCSessionID = OSAllocatedUnfairLock<UUID?>(initialState: nil)

        let mock = MockFrameExchange(
            localID: clientEndpointID,
            path: .localDirect
        ) { [desktopID, serverEndpointID, clientEndpointID, deviceID] frame, _ in
            switch frame.kind {
            case .authenticatedHello:
                let accepted = RemoteHelloAccepted(
                    desktopInstanceID: desktopID,
                    serverEndpointID: serverEndpointID,
                    clientEndpointID: clientEndpointID,
                    deviceID: deviceID,
                    sessionID: sessionID,
                    serverAddress: refreshedAddress
                )
                return try RemoteWireFrame(kind: .helloAccepted, messageID: frame.messageID, encoding: accepted)
            case .rpcRequest:
                observedRPCSessionID.withLock { $0 = frame.sessionID }
                let diag = RemoteDiagnostics(gatewayState: "running", pairedDevice: true)
                let rpcResponse = try RemoteRPCResponse(result: JSONEncoder().encode(diag))
                return try RemoteWireFrame(kind: .rpcResponse, messageID: frame.messageID, encoding: rpcResponse)
            default:
                XCTFail("Unexpected frame kind \(frame.kind)")
                return RemoteWireFrame(kind: .heartbeat, messageID: frame.messageID)
            }
        }

        let transport = makeTransport(exchange: mock)
        XCTAssertEqual(transport.irohPath, .localDirect)
        XCTAssertNil(transport.refreshedServerAddress)

        try await transport.authenticate()
        XCTAssertEqual(transport.refreshedServerAddress, refreshedAddress)

        let diagnostics = try await transport.diagnostics()
        XCTAssertEqual(diagnostics.gatewayState, "running")
        XCTAssertEqual(observedRPCSessionID.withLock { $0 }, sessionID)

        // close() is idempotent.
        transport.close()
        transport.close()
        XCTAssertEqual(mock.closeCount, 1)
    }

    func testConcurrentRPCsAreRaceFreeAndCorrelateResponses() async throws {
        let sessionID = UUID()
        let mock = MockFrameExchange(localID: clientEndpointID, path: .internetDirect) { [desktopID, serverEndpointID, clientEndpointID, deviceID] frame, operation in
            if frame.kind == .authenticatedHello {
                let accepted = RemoteHelloAccepted(
                    desktopInstanceID: desktopID,
                    serverEndpointID: serverEndpointID,
                    clientEndpointID: clientEndpointID,
                    deviceID: deviceID,
                    sessionID: sessionID
                )
                return try RemoteWireFrame(kind: .helloAccepted, messageID: frame.messageID, encoding: accepted)
            }

            // Introduce small jitter so concurrent requests overlap in flight.
            try await Task.sleep(for: .milliseconds(Int.random(in: 1 ... 5)))
            let payload: Data
            switch operation {
            case .diagnostics:
                payload = try JSONEncoder().encode(RemoteDiagnostics(gatewayState: "running", pairedDevice: true))
            case .workspaces:
                payload = try JSONEncoder().encode([
                    RemoteWorkspaceSummary(workspaceID: "ws-1", name: "Repo", isOpen: true)
                ])
            case .sessions:
                payload = try JSONEncoder().encode([RemoteSessionSummary]())
            case .agents:
                payload = try JSONEncoder().encode([RemoteAgentDescriptor]())
            default:
                payload = try JSONEncoder().encode([RemoteWorkflowDescriptor]())
            }
            let response = RemoteRPCResponse(result: payload)
            return try RemoteWireFrame(kind: .rpcResponse, messageID: frame.messageID, encoding: response)
        }

        let transport = makeTransport(exchange: mock)
        try await transport.authenticate()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for iteration in 0 ..< 40 {
                group.addTask {
                    switch iteration % 4 {
                    case 0:
                        let diag = try await transport.diagnostics()
                        XCTAssertEqual(diag.gatewayState, "running")
                    case 1:
                        let workspaces = try await transport.workspaces()
                        XCTAssertEqual(workspaces.first?.workspaceID, "ws-1")
                    case 2:
                        let sessions = try await transport.sessions()
                        XCTAssertTrue(sessions.isEmpty)
                    default:
                        _ = transport.refreshedServerAddress
                        XCTAssertEqual(transport.irohPath, .internetDirect)
                        let workflows = try await transport.workflows()
                        XCTAssertTrue(workflows.isEmpty)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    func testEmptyEventFrameBacksOffWithoutBusyLooping() async throws {
        let pollCount = OSAllocatedUnfairLock(initialState: 0)
        let event1 = RemoteEvent(desktopInstanceID: desktopID, sequence: 1, type: .sessionUpdated)

        let mock = MockFrameExchange(localID: clientEndpointID) { frame, _ in
            XCTAssertEqual(frame.kind, .eventSubscribe)
            let count = pollCount.withLock { value -> Int in
                value += 1
                return value
            }
            // Return empty event frames for the first three polls, then deliver one real event,
            // then heartbeats so subsequent polls also pace cleanly.
            switch count {
            case 1 ... 3:
                return try RemoteWireFrame(kind: .event, messageID: frame.messageID, encoding: [RemoteEvent]())
            case 4:
                return try RemoteWireFrame(kind: .event, messageID: frame.messageID, encoding: [event1])
            default:
                return RemoteWireFrame(kind: .heartbeat, messageID: frame.messageID)
            }
        }

        let idleDelay: Duration = .milliseconds(50)
        let transport = makeTransport(exchange: mock, eventIdleDelay: idleDelay)

        let start = ContinuousClock.now
        var iterator = transport.events(after: 0).makeAsyncIterator()
        let received = try await iterator.next()
        let elapsed = start.duration(to: .now)

        XCTAssertEqual(received, event1)
        // Three empty .event([]) responses must sleep ~3 * 50ms rather than spinning immediately.
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(120))
        let pollsAtDelivery = pollCount.withLock { $0 }
        XCTAssertGreaterThanOrEqual(pollsAtDelivery, 4)
        XCTAssertLessThanOrEqual(pollsAtDelivery, 6)
    }

    func testFirstSnapshotConfirmsSyncTicket() async throws {
        let sessionID = UUID()
        let syncTicket = UUID()
        let confirmedTicket = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        let expectedSnapshot = RemoteSnapshot(
            desktop: RemoteDesktopSummary(
                instanceID: desktopID,
                displayName: "Mac",
                appVersion: "1.0",
                isAvailable: true
            ),
            connection: RemoteConnectionSummary(state: .connected),
            authorization: RemoteAuthorizationState(defaultLevel: .control),
            eventCursor: 7
        )

        let mock = MockFrameExchange(localID: clientEndpointID) { [desktopID, serverEndpointID, clientEndpointID, deviceID] frame, operation in
            switch frame.kind {
            case .authenticatedHello:
                let accepted = RemoteHelloAccepted(
                    desktopInstanceID: desktopID,
                    serverEndpointID: serverEndpointID,
                    clientEndpointID: clientEndpointID,
                    deviceID: deviceID,
                    sessionID: sessionID
                )
                return try RemoteWireFrame(kind: .helloAccepted, messageID: frame.messageID, encoding: accepted)
            case .rpcRequest:
                XCTAssertEqual(operation, .snapshot)
                let data = try JSONEncoder().encode(expectedSnapshot)
                let rpcResponse = RemoteRPCResponse(result: data, syncTicket: syncTicket, compressSnapshot: true)
                return try RemoteWireFrame(kind: .rpcResponse, messageID: frame.messageID, encoding: rpcResponse)
            case .syncConfirm:
                XCTAssertEqual(frame.sessionID, sessionID)
                let ticket = try frame.decodedPayload(as: UUID.self, expectedKind: .syncConfirm)
                confirmedTicket.withLock { $0 = ticket }
                return try RemoteWireFrame(kind: .syncConfirmed, messageID: frame.messageID, encoding: ticket)
            default:
                XCTFail("Unexpected frame kind \(frame.kind)")
                return RemoteWireFrame(kind: .heartbeat, messageID: frame.messageID)
            }
        }

        let transport = makeTransport(exchange: mock)
        try await transport.authenticate()

        var diagnostics = RemoteReconnectDiagnostics.Attempt()
        let snapshot = try await transport.firstSnapshot(diagnostics: &diagnostics)

        XCTAssertEqual(snapshot, expectedSnapshot)
        XCTAssertEqual(confirmedTicket.withLock { $0 }, syncTicket)
        XCTAssertEqual(diagnostics.stage, .syncConfirmation)
    }

    func testBoundedEventStreamProtectsAgainstStalledConsumer() async throws {
        let batches = [
            RemoteEvent(desktopInstanceID: desktopID, sequence: 1, type: .sessionUpdated),
            RemoteEvent(desktopInstanceID: desktopID, sequence: 2, type: .sessionUpdated),
            RemoteEvent(desktopInstanceID: desktopID, sequence: 3, type: .sessionUpdated),
            RemoteEvent(desktopInstanceID: desktopID, sequence: 4, type: .sessionUpdated)
        ]
        let pollCount = OSAllocatedUnfairLock(initialState: 0)

        let mock = MockFrameExchange(localID: clientEndpointID) { frame, _ in
            XCTAssertEqual(frame.kind, .eventSubscribe)
            let index = pollCount.withLock { value -> Int in
                value += 1
                return value
            }
            if index == 1 {
                return try RemoteWireFrame(kind: .event, messageID: frame.messageID, encoding: batches)
            }
            return RemoteWireFrame(kind: .heartbeat, messageID: frame.messageID)
        }

        // Capacity of 2: yielding 4 events without a waiting consumer overflows on the 3rd event
        // and finishes the stream with snapshotRequired so memory stays bounded.
        let transport = makeTransport(
            exchange: mock,
            eventIdleDelay: .milliseconds(10),
            eventStreamBufferCapacity: 2
        )

        let stream = transport.events(after: 0)
        // Give the producer task time to receive the batch and hit the buffer limit.
        try await Task.sleep(for: .milliseconds(50))

        var received: [RemoteEvent] = []
        do {
            for try await event in stream {
                received.append(event)
            }
            XCTFail("Expected bounded event stream to terminate with snapshotRequired on overflow")
        } catch RemoteGatewayError.snapshotRequired {
            // Expected recovery signal when consumer falls behind bounded capacity.
        }

        XCTAssertEqual(received.map(\.sequence), [1, 2])
        XCTAssertEqual(pollCount.withLock { $0 }, 1)
    }

    private func makeTransport(
        exchange: any FrameExchanging,
        eventIdleDelay: Duration = .milliseconds(50),
        eventStreamBufferCapacity: Int = 256
    ) -> RemoteIrohGatewayTransport {
        RemoteIrohGatewayTransport(
            exchange: exchange,
            desktopInstanceID: desktopID,
            deviceID: deviceID,
            credential: "test-credential",
            expectedServerEndpointID: serverEndpointID,
            eventIdleDelay: eventIdleDelay,
            eventStreamBufferCapacity: eventStreamBufferCapacity
        )
    }
}

private final class MockFrameExchange: FrameExchanging {
    let path: RemoteIrohPathKind
    private let localID: String
    private let handler: @Sendable (RemoteWireFrame, RemoteRPCOperation?) async throws -> RemoteWireFrame
    private let counts = OSAllocatedUnfairLock(initialState: (closes: 0, shutdowns: 0))

    var closeCount: Int { counts.withLock(\.closes) }

    init(
        localID: String,
        path: RemoteIrohPathKind = .relay,
        handler: @escaping @Sendable (RemoteWireFrame, RemoteRPCOperation?) async throws -> RemoteWireFrame
    ) {
        self.localID = localID
        self.path = path
        self.handler = handler
    }

    func exchange(_ frame: RemoteWireFrame, read operation: RemoteRPCOperation?) async throws -> RemoteWireFrame {
        try await handler(frame, operation)
    }

    func localEndpointID() throws -> String {
        localID
    }

    func close() {
        counts.withLock { $0.closes += 1 }
    }

    func shutdown() async {
        counts.withLock { $0.shutdowns += 1 }
    }
}

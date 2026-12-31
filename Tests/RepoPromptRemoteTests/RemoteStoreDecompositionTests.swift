import Foundation
import RepoPromptIrohTransport
@testable import RepoPromptRemote
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import SwiftUI
import XCTest

final class RemoteStoreDecompositionTests: XCTestCase {

    // MARK: - 1. refreshSnapshot nil-epoch & snapshotRequired forced replacement

    @MainActor
    func testRefreshSnapshotAcceptsLowerCursorWhenEpochIsNilAndWhenForceReplaced() async throws {
        let credential = makeCredential()
        let store = InMemoryCredentialStore(record: .paired(credential))
        let transport = MockCandidateTransport()
        let epochA = UUID()

        // Start with a nil-epoch snapshot at cursor 50 (older Mac).
        transport.snapshotQueue = [
            makeSnapshot(cursor: 50, epoch: nil),
            // Mac restarts with nil epoch and lower cursor 2.
            makeSnapshot(cursor: 2, epoch: nil),
            // Upgrade to non-nil epochA at cursor 20.
            makeSnapshot(cursor: 20, epoch: epochA),
            // Stale snapshot from same non-nil epochA with lower cursor 5 (rejected unless forced).
            makeSnapshot(cursor: 5, epoch: epochA),
            // Same non-nil epochA with lower cursor 5, forced (accepted on snapshotRequired).
            makeSnapshot(cursor: 5, epoch: epochA)
        ]

        let model = makeModel(store: store, open: { _, _, _, _ in transport })
        defer { model.disconnect() }
        await waitUntil { model.connectionState == .connected }
        XCTAssertEqual(model.snapshot?.eventCursor, 50)

        // Nil-epoch lower cursor must be accepted instead of spinning forever.
        try await model.refreshSnapshot()
        XCTAssertEqual(model.snapshot?.eventCursor, 2)

        // Non-nil epochA cursor 20 accepted.
        try await model.refreshSnapshot()
        XCTAssertEqual(model.snapshot?.eventCursor, 20)

        // Same non-nil epochA lower cursor 5 ignored when not forced.
        try await model.refreshSnapshot(forceReplace: false)
        XCTAssertEqual(model.snapshot?.eventCursor, 20)

        // Forced replacement (as on `snapshotRequired`) accepts even same non-nil epoch lower cursor.
        try await model.refreshSnapshot(forceReplace: true)
        XCTAssertEqual(model.snapshot?.eventCursor, 5)
    }

    // MARK: - 2. Voice isTransient classification

    @MainActor
    func testVoiceIsTransientMatchesTransportErrorAndMacUnavailableOnly() {
        XCTAssertTrue(RemoteWorkspaceVoiceController.isTransient(TransportError.Failure("stream reset")))
        XCTAssertTrue(RemoteWorkspaceVoiceController.isTransient(URLError(.networkConnectionLost)))
        XCTAssertTrue(RemoteWorkspaceVoiceController.isTransient(RemoteWorkspaceVoiceConnectionError.macUnavailable))
        XCTAssertTrue(RemoteWorkspaceVoiceController.isTransient(
            RemoteGatewayError.requestRejected(.init(code: "busy", message: "retry", retryable: true))
        ))

        XCTAssertFalse(RemoteWorkspaceVoiceController.isTransient(RemoteIrohTransportError.serverEndpointMismatch))
        XCTAssertFalse(RemoteWorkspaceVoiceController.isTransient(RemoteIrohTransportError.bindingUnavailable))
        XCTAssertFalse(RemoteWorkspaceVoiceController.isTransient(RemoteWorkspaceVoiceConnectionError.microphoneDenied))
        XCTAssertFalse(RemoteWorkspaceVoiceController.isTransient(RemoteWorkspaceVoiceConnectionError.peerUnavailable))
        XCTAssertFalse(RemoteWorkspaceVoiceController.isTransient(RemoteWorkspaceVoiceConnectionError.timedOut))
        XCTAssertFalse(RemoteWorkspaceVoiceController.isTransient(RemoteWorkspaceVoiceConnectionError.endedByMac("ended")))
        XCTAssertFalse(RemoteWorkspaceVoiceController.isTransient(
            RemoteGatewayError.requestRejected(.init(code: "forbidden", message: "nope", retryable: false))
        ))
    }

    // MARK: - 3. retryConnection interrupts backoff & no backoff penalty on cancellation

    @MainActor
    func testRetryConnectionResetsBackoffAndInterruptsSleepingRecovery() async throws {
        let credential = makeCredential()
        let store = InMemoryCredentialStore(record: .paired(credential))
        let ready = MockCandidateTransport()
        var dials = 0
        let model = makeModel(store: store, open: { _, _, _, _ in
            dials += 1
            if dials == 1 {
                throw TransportError.Failure("timed out connecting endpoint")
            }
            return ready
        })
        defer { model.disconnect() }

        // Wait until first dial fails and enters backoff sleep (~2s).
        await waitUntil { dials == 1 && model.connectionIssue != nil && model.isRecovering }
        let retryStart = ContinuousClock.now
        model.retryConnection()

        await waitUntil(timeout: .seconds(1)) { model.connectionState == .connected }
        let elapsed = retryStart.duration(to: .now)
        XCTAssertEqual(dials, 2)
        XCTAssertLessThan(elapsed, .seconds(1), "Explicit retryConnection() must interrupt backoff sleep immediately")
    }

    @MainActor
    func testBackgroundCancellationDoesNotEscalateBackoff() async throws {
        let credential = makeCredential()
        let store = InMemoryCredentialStore(record: .paired(credential))
        let stale = MockCandidateTransport()
        let ready = MockCandidateTransport()
        var dials = 0
        var resumeFirstDial: CheckedContinuation<Void, Never>?

        let model = makeModel(store: store, open: { _, _, _, _ in
            dials += 1
            if dials == 1 {
                await withCheckedContinuation { resumeFirstDial = $0 }
                return stale
            }
            return ready
        })
        defer { model.disconnect() }

        await waitUntil { resumeFirstDial != nil }
        // Background while first dial is in flight -> cancels attempt.
        model.setSceneActive(false)
        resumeFirstDial?.resume()
        await waitUntil { stale.wasClosed }

        // Return to foreground -> should NOT be penalized by failed backoff; retry immediately.
        let foregroundAt = ContinuousClock.now
        model.setSceneActive(true)
        await waitUntil(timeout: .seconds(1)) { model.connectionState == .connected }
        XCTAssertEqual(dials, 2)
        XCTAssertLessThan(foregroundAt.duration(to: .now), .seconds(1))
    }

    // MARK: - 4. Pairing confirmation persisted even if cancelled right after Mac accepts

    @MainActor
    func testConfirmPairingPersistsPairedCredentialBeforeCancellationCheck() async throws {
        let attempt = makeAttempt()
        let credential = makeCredential(from: attempt)
        let store = InMemoryCredentialStore(record: .confirming(credential, attemptID: attempt.id))
        let transport = MockCandidateTransport()
        var modelRef: RemoteAppModel?

        transport.onConfirm = { _ in
            // Simulate a brief scene deactivation right as the Mac accepts confirmPairing.
            modelRef?.setSceneActive(false)
        }

        let model = makeModel(store: store, open: { _, _, _, _ in transport })
        modelRef = model
        defer { model.disconnect() }

        await waitUntil { store.record == .paired(credential) }
        XCTAssertTrue(model.isPaired)
        XCTAssertEqual(store.record, .paired(credential))
        XCTAssertEqual(transport.confirmations, [attempt.id])
    }

    // MARK: - 5. NotificationDelegate buffering & strict crypto verification

    @MainActor
    func testNotificationBridgeBuffersColdLaunchTokenAndPayloadUntilManagerAttaches() throws {
        let bridge = RemoteNotificationBridge()
        let credential = makeCredential()
        let sessionID = UUID()
        let payload = RemoteNotificationPayload(
            category: .agentNeedsInput,
            desktopInstanceID: credential.desktopInstanceID,
            sessionID: sessionID,
            title: "Needs input",
            body: "Approve"
        )
        let envelope = try RemoteNotificationCrypto.seal(
            payload,
            credential: credential.credential,
            desktopInstanceID: credential.desktopInstanceID,
            deviceID: credential.deviceID
        )
        let encoded = try JSONEncoder().encode(envelope).base64EncodedString()

        // Deliver token and notification BEFORE any RemoteNotificationManager attaches.
        bridge.receiveDeviceToken("deadbeef1234")
        bridge.receiveNotification(["remoteEnvelope": encoded])

        let manager = RemoteNotificationManager(defaults: nil, bridge: bridge)
        var registeredToken: String?
        manager.attach(callbacks: .init(
            storedCredential: { credential },
            isConnected: { false },
            hasGateway: { true },
            registerDeviceToken: { registeredToken = $0.deviceToken },
            refreshDiagnosticsIfSettingsOpen: {},
            startConnectionRecovery: {},
            presentError: { _ in }
        ))

        XCTAssertEqual(registeredToken, "deadbeef1234")
        XCTAssertEqual(manager.pendingSessionID, sessionID)
        XCTAssertEqual(manager.notificationStatus, "Received agent needs input notification")
    }

    @MainActor
    func testNotificationManagerRejectsCleartextMalformedAndWrongCredentialPayloadsWithoutClobberingPendingSession() throws {
        let bridge = RemoteNotificationBridge()
        let credential = makeCredential()
        let manager = RemoteNotificationManager(defaults: nil, bridge: bridge)
        var activeCredential: StoredRemoteCredential? = credential
        manager.attach(callbacks: .init(
            storedCredential: { activeCredential },
            isConnected: { true },
            hasGateway: { true },
            registerDeviceToken: { _ in },
            refreshDiagnosticsIfSettingsOpen: {},
            startConnectionRecovery: {},
            presentError: { _ in }
        ))

        let existingSessionID = UUID()
        manager.setPendingSessionID(existingSessionID)

        // 1. Cleartext userInfo without remoteEnvelope must be rejected and NOT overwrite pendingSessionID.
        let spoofedSessionID = UUID()
        manager.handleRemoteNotification([
            "sessionID": spoofedSessionID.uuidString,
            "category": "completed"
        ])
        XCTAssertEqual(manager.pendingSessionID, existingSessionID)
        XCTAssertEqual(manager.notificationStatus, "Received an invalid notification envelope.")

        // 2. Malformed remoteEnvelope with cleartext fallback fields must be rejected.
        manager.handleRemoteNotification([
            "remoteEnvelope": "not-valid-base64!!!",
            "sessionID": spoofedSessionID.uuidString,
            "category": "completed"
        ])
        XCTAssertEqual(manager.pendingSessionID, existingSessionID)
        XCTAssertEqual(manager.notificationStatus, "Received an invalid notification envelope.")

        // 3. Valid envelope signed with a different credential must be rejected.
        let wrongEnvelope = try RemoteNotificationCrypto.seal(
            RemoteNotificationPayload(
                category: .failed,
                desktopInstanceID: credential.desktopInstanceID,
                sessionID: spoofedSessionID,
                title: "Spoof",
                body: "Bad key"
            ),
            credential: "wrong-credential",
            desktopInstanceID: credential.desktopInstanceID,
            deviceID: credential.deviceID
        )
        let wrongBase64 = try JSONEncoder().encode(wrongEnvelope).base64EncodedString()
        manager.handleRemoteNotification([
            "remoteEnvelope": wrongBase64,
            "sessionID": spoofedSessionID.uuidString
        ])
        XCTAssertEqual(manager.pendingSessionID, existingSessionID)
        XCTAssertEqual(manager.notificationStatus, "Received an invalid notification envelope.")

        // 4. Valid envelope with `sessionID == nil` must NOT overwrite existing `pendingSessionID` with nil.
        let sessionlessEnvelope = try RemoteNotificationCrypto.seal(
            RemoteNotificationPayload(
                category: .completed,
                desktopInstanceID: credential.desktopInstanceID,
                sessionID: nil,
                title: "Done",
                body: "No session"
            ),
            credential: credential.credential,
            desktopInstanceID: credential.desktopInstanceID,
            deviceID: credential.deviceID
        )
        let sessionlessBase64 = try JSONEncoder().encode(sessionlessEnvelope).base64EncodedString()
        manager.handleRemoteNotification(["remoteEnvelope": sessionlessBase64])
        XCTAssertEqual(manager.pendingSessionID, existingSessionID)
        XCTAssertEqual(manager.notificationStatus, "Received completed notification")

        // 5. Missing storedCredential rejects even a previously valid envelope.
        activeCredential = nil
        manager.handleRemoteNotification(["remoteEnvelope": sessionlessBase64])
        XCTAssertEqual(manager.pendingSessionID, existingSessionID)
        XCTAssertEqual(manager.notificationStatus, "Received an invalid notification envelope.")
    }

    // MARK: - 6. Unpair coordinator deadline cancels operationTask & unpair Keychain ordering & banner

    @MainActor
    func testUnpairCoordinatorDeadlineCancelsOperationTaskDirectly() async {
        var wasTaskCancelled = false
        var outcomes: [RemoteUnpairRemoteOutcome] = []

        let work = RemoteUnpairCoordinator.startBestEffort(
            attempts: [RemoteUnpairAttempt(
                transportDescription: "hanging dial",
                run: {
                    // Simulate an in-flight dial whose `cancel` closure cannot yet close a nil transport
                    // and instead relies on Swift task cancellation.
                    do {
                        try await Task.sleep(for: .seconds(20))
                    } catch is CancellationError {
                        wasTaskCancelled = true
                        throw CancellationError()
                    }
                },
                cancel: {}
            )],
            timeout: .milliseconds(30),
            localCleanup: {},
            onCompletion: { outcomes.append($0) }
        )

        await work.task.value
        XCTAssertTrue(wasTaskCancelled, "Deadline timeout must cancel operationTask so hanging dials stop immediately")
        XCTAssertEqual(outcomes, [.timedOut])
    }

    @MainActor
    func testUnpairUsesReadOnlyIdentityAndAbortsRemoteRevokeOnKeychainFailure() async {
        let credential = makeCredential()
        let store = InMemoryCredentialStore(record: .paired(credential))
        store.failNextDelete = true
        var generatedThrowawayKey = false
        var unpairCalledOnMac = false

        let transport = MockCandidateTransport()
        transport.onUnpair = { unpairCalledOnMac = true }

        let identityStore = RemoteIrohIdentityStore(
            read: { nil },
            write: { _ in generatedThrowawayKey = true },
            delete: {},
            generate: {
                generatedThrowawayKey = true
                return Data(repeating: 9, count: 32)
            }
        )
        let model = RemoteAppModel(
            credentialStore: store,
            irohIdentityStore: identityStore,
            connectionFactory: .init(
                prepare: { _, _, _, _, _ in throw MockFault.unexpected },
                open: { _, _, _, _ in transport }
            ),
            monitorNetwork: false,
            modelShortcutDefaults: nil,
            reconnectHistoryDefaults: nil,
            notificationDefaults: nil,
            notificationBridge: RemoteNotificationBridge()
        )
        defer { model.disconnect() }

        // Force disconnect so preferredGateway is nil when unpairing, exercising the identity read path.
        model.disconnect()
        model.unpair()

        XCTAssertFalse(generatedThrowawayKey, "unpair() must never synthesize a throwaway Keychain key via loadOrCreate()")
        XCTAssertFalse(unpairCalledOnMac, "unpair() must not revoke Mac if local Keychain deletion fails")
        XCTAssertTrue(model.isPaired)
        XCTAssertTrue(model.connectionIssue?.contains("Keychain") == true)
    }

    @MainActor
    func testBeginPairingCancelsUnpairAndClearsStuckRemovingBanner() async {
        let credential = makeCredential()
        let store = InMemoryCredentialStore(record: .paired(credential))
        let transport = MockCandidateTransport()
        var resumeUnpair: CheckedContinuation<Void, Error>?
        transport.onUnpairAsync = {
            try await withCheckedThrowingContinuation { resumeUnpair = $0 }
        }

        let model = makeModel(store: store, open: { _, _, _, _ in transport })
        await waitUntil { model.connectionState == .connected }

        model.unpair()
        XCTAssertEqual(model.connectionIssue, "Removing pairing from the Mac…")

        model.beginPairing()
        XCTAssertNil(model.connectionIssue, "beginPairing() must clear the unpair status banner")
        XCTAssertTrue(model.showingPairing)
        XCTAssertEqual(model.connectionState, .discovering)
        resumeUnpair?.resume(throwing: CancellationError())
    }

    // MARK: - 7. Transcript Timeline: combinedPage, non-overlapping gap, detail invalidation, separate tracks

    func testCombinedPagePreservesNewestMetadataAndChatConfiguration() throws {
        let sessionID = UUID()
        let epoch = UUID()
        let config = RemoteChatConfiguration(
            selection: RemoteAgentSelection(agentID: "codexExec", modelID: "gpt-6.3", reasoningEffort: "high")
        )
        let existing = [transcriptItem(index: 1)]
        var batch = RemoteTranscriptRecentRefreshBatch(existingItems: existing)

        let newestPage = RemoteTranscriptPage(
            sessionID: sessionID,
            items: [transcriptItem(index: 4), transcriptItem(index: 5)],
            eventCursor: 99,
            pagingMode: .recentBackward,
            olderCursor: transcriptCursor(index: 4),
            hasOlder: true,
            transcriptRevision: 42,
            transcriptRevisionEpoch: epoch,
            chatConfiguration: config
        )
        let olderPage = RemoteTranscriptPage(
            sessionID: sessionID,
            items: [transcriptItem(index: 1), transcriptItem(index: 2), transcriptItem(index: 3)],
            eventCursor: 50,
            pagingMode: .recentBackward,
            olderCursor: transcriptCursor(index: 1),
            hasOlder: false,
            transcriptRevision: 20,
            transcriptRevisionEpoch: nil,
            chatConfiguration: nil
        )

        XCTAssertFalse(batch.append(newestPage))
        XCTAssertTrue(batch.append(olderPage))

        let combined = try batch.combinedPage(requestedRevision: 10)
        XCTAssertEqual(combined.chatConfiguration, config)
        XCTAssertEqual(combined.eventCursor, 99)
        XCTAssertEqual(combined.transcriptRevision, 42)
        XCTAssertEqual(combined.transcriptRevisionEpoch, epoch)
        XCTAssertEqual(combined.olderCursor, transcriptCursor(index: 1))
        XCTAssertEqual(combined.hasOlder, false)
    }

    func testInitialPageWithoutOverlapReplacesStaleTimelineInsteadOfCreatingGap() {
        let sessionID = UUID()
        var timeline = RemoteTranscriptTimelineState()

        let first = timeline.begin(.initial)
        XCTAssertTrue(timeline.apply(
            RemoteTranscriptPage(
                sessionID: sessionID,
                items: [transcriptItem(index: 1), transcriptItem(index: 2)],
                pagingMode: .recentBackward,
                olderCursor: transcriptCursor(index: 1),
                hasOlder: true,
                transcriptRevision: 2
            ),
            kind: .initial,
            generation: first
        ))

        // Reconnect after >100 items arrived: incoming page has zero overlap with [1, 2].
        let reconnect = timeline.begin(.initial)
        let result = timeline.applyCapturingInvalidatedDetails(
            RemoteTranscriptPage(
                sessionID: sessionID,
                items: [transcriptItem(index: 150), transcriptItem(index: 151)],
                pagingMode: .recentBackward,
                olderCursor: transcriptCursor(index: 150),
                hasOlder: true,
                transcriptRevision: 151
            ),
            kind: .initial,
            generation: reconnect
        )
        XCTAssertTrue(result.applied)
        XCTAssertEqual(timeline.orderedItems.map(\.sequenceIndex), [150, 151])
        XCTAssertEqual(timeline.olderCursor, transcriptCursor(index: 150))
        XCTAssertEqual(timeline.hasOlder, true)
        XCTAssertEqual(result.invalidatedDetailIDs, [uuid(1), uuid(2)])
    }

    func testMergeInvalidatesUpdatedToolDetailAndPreservesUnchangedDetail() {
        let sessionID = UUID()
        var timeline = RemoteTranscriptTimelineState()
        let toolID = uuid(10)
        let runningTool = RemoteTranscriptItem(
            id: toolID,
            turnID: uuid(1010),
            timestamp: Date(timeIntervalSince1970: 10),
            sequenceIndex: 10,
            kind: .activity,
            semanticKind: .compactActivity,
            role: "tool",
            text: "Running build",
            toolName: "shell",
            toolStatus: "running",
            detailAvailable: true,
            detailText: "partial",
            detail: RemoteTranscriptDetail(argumentsJSON: "{}")
        )
        let initial = timeline.begin(.initial)
        XCTAssertTrue(timeline.apply(
            RemoteTranscriptPage(sessionID: sessionID, items: [runningTool], pagingMode: .recentBackward),
            kind: .initial,
            generation: initial
        ))

        // Unchanged tool update preserves cached detail and does not invalidate.
        let sameToolSummary = RemoteTranscriptItem(
            id: toolID,
            turnID: uuid(1010),
            timestamp: Date(timeIntervalSince1970: 10),
            sequenceIndex: 10,
            kind: .activity,
            semanticKind: .compactActivity,
            role: "tool",
            text: "Running build",
            toolName: "shell",
            toolStatus: "running",
            detailAvailable: true
        )
        let latest1 = timeline.begin(.latest)
        let unchangedResult = timeline.applyCapturingInvalidatedDetails(
            RemoteTranscriptPage(sessionID: sessionID, items: [sameToolSummary], pagingMode: .recentBackward),
            kind: .latest,
            generation: latest1
        )
        XCTAssertTrue(unchangedResult.applied)
        XCTAssertTrue(unchangedResult.invalidatedDetailIDs.isEmpty)
        XCTAssertEqual(timeline.itemsByID[toolID]?.detailText, "partial")

        // Tool finishes (`toolStatus` changes to "completed") -> invalidates detail ID so store resets detail state.
        let finishedToolSummary = RemoteTranscriptItem(
            id: toolID,
            turnID: uuid(1010),
            timestamp: Date(timeIntervalSince1970: 10),
            sequenceIndex: 10,
            kind: .activity,
            semanticKind: .compactActivity,
            role: "tool",
            text: "Running build",
            toolName: "shell",
            toolStatus: "completed",
            detailAvailable: true
        )
        let latest2 = timeline.begin(.latest)
        let changedResult = timeline.applyCapturingInvalidatedDetails(
            RemoteTranscriptPage(sessionID: sessionID, items: [finishedToolSummary], pagingMode: .recentBackward),
            kind: .latest,
            generation: latest2
        )
        XCTAssertTrue(changedResult.applied)
        XCTAssertEqual(changedResult.invalidatedDetailIDs, [toolID])
        XCTAssertNil(timeline.itemsByID[toolID]?.detail)
    }

    func testOlderAndLatestTracksDoNotInvalidateEachOther() {
        let sessionID = UUID()
        var timeline = RemoteTranscriptTimelineState()
        let initial = timeline.begin(.initial)
        XCTAssertTrue(timeline.apply(
            RemoteTranscriptPage(
                sessionID: sessionID,
                items: [transcriptItem(index: 4), transcriptItem(index: 5)],
                pagingMode: .recentBackward,
                olderCursor: transcriptCursor(index: 4),
                hasOlder: true,
                transcriptRevision: 5
            ),
            kind: .initial,
            generation: initial
        ))

        let olderGen = timeline.begin(.older)
        let latestGen = timeline.begin(.latest)

        // Latest arrives while older is in flight: both succeed!
        XCTAssertTrue(timeline.apply(
            RemoteTranscriptPage(
                sessionID: sessionID,
                items: [transcriptItem(index: 5), transcriptItem(index: 6)],
                pagingMode: .recentBackward,
                olderCursor: transcriptCursor(index: 5),
                hasOlder: true,
                transcriptRevision: 6
            ),
            kind: .latest,
            generation: latestGen
        ))
        XCTAssertEqual(timeline.olderPageState, .loading)

        XCTAssertTrue(timeline.apply(
            RemoteTranscriptPage(
                sessionID: sessionID,
                items: [transcriptItem(index: 2), transcriptItem(index: 3)],
                pagingMode: .recentBackward,
                olderCursor: transcriptCursor(index: 2),
                hasOlder: false,
                transcriptRevision: 5
            ),
            kind: .older,
            generation: olderGen
        ))
        XCTAssertEqual(timeline.orderedItems.map(\.sequenceIndex), [2, 3, 4, 5, 6])
        XCTAssertEqual(timeline.olderPageState, .idle)
        XCTAssertFalse(timeline.presentationElements.isEmpty)
    }

    // MARK: - 8. TranscriptStore: nil cursor guard, revision advancement, LRU eviction

    @MainActor
    func testTranscriptStoreNilCursorGuardRevisionRetryAndLRUEviction() async {
        let store = RemoteTranscriptStore(maxCachedTimelines: 2)
        let s1 = UUID()
        let s2 = UUID()
        let s3 = UUID()

        // Apply timeline with hasOlder = true but olderCursor = nil.
        let badPage = RemoteTranscriptPage(
            sessionID: s1,
            items: [transcriptItem(index: 1)],
            pagingMode: .recentBackward,
            olderCursor: nil,
            hasOlder: true,
            transcriptRevision: 1
        )
        let transport = MockCandidateTransport()
        store.applyTranscriptPage(badPage, kind: .initial, generation: 0, for: s1, visibleSessionID: s1)
        // `loadMoreTranscript` must bail out BEFORE transitioning `olderPageState` to `.loading`.
        store.loadMoreTranscript(for: s1, gateway: transport, visibleSessionID: s1, onError: { _ in })
        XCTAssertEqual(store.timeline(for: s1)?.olderPageState, .idle)

        // Revision must NOT advance when refreshLatestTranscript fails, so retry runs on next signal.
        var recentCalls = 0
        transport.onRecentTranscript = { _, _ in
            recentCalls += 1
            if recentCalls == 1 {
                throw TransportError.Failure("transient failure")
            }
            return RemoteTranscriptPage(
                sessionID: s1,
                items: [self.transcriptItem(index: 1), self.transcriptItem(index: 2)],
                pagingMode: .recentBackward,
                hasOlder: false,
                transcriptRevision: 2
            )
        }

        store.handleTranscriptRevision(
            sessionID: s1,
            revision: 2,
            isVisible: true,
            gateway: transport,
            visibleSessionID: s1,
            onAcknowledge: { _ in },
            onMarkUnread: { _ in },
            onError: { _ in }
        )
        await waitUntil { recentCalls == 1 && store.timeline(for: s1)?.latestRefreshState != .loading }
        XCTAssertEqual(store.knownTranscriptRevisions[s1], 1, "Failed refresh must not advance knownTranscriptRevisions")

        // Second notification at the same revision 2 retries and succeeds.
        store.handleTranscriptRevision(
            sessionID: s1,
            revision: 2,
            isVisible: true,
            gateway: transport,
            visibleSessionID: s1,
            onAcknowledge: { _ in },
            onMarkUnread: { _ in },
            onError: { _ in }
        )
        await waitUntil { store.knownTranscriptRevisions[s1] == 2 }
        XCTAssertEqual(store.transcriptItems(for: s1).map(\.sequenceIndex), [1, 2])
        XCTAssertEqual(store.transcriptItems(for: s1.uuidString).map(\.sequenceIndex), [1, 2])

        // LRU eviction keeps at most 2 timelines while preserving visible session s1.
        store.applyTranscriptPage(
            RemoteTranscriptPage(sessionID: s2, items: [transcriptItem(index: 1)], pagingMode: .recentBackward),
            kind: .initial, generation: 0, for: s2, visibleSessionID: s1
        )
        store.applyTranscriptPage(
            RemoteTranscriptPage(sessionID: s3, items: [transcriptItem(index: 1)], pagingMode: .recentBackward),
            kind: .initial, generation: 0, for: s3, visibleSessionID: s1
        )
        XCTAssertEqual(store.transcriptTimelinesBySessionID.count, 2)
        XCTAssertNotNil(store.timeline(for: s1), "Visible session must not be evicted")
        XCTAssertNil(store.timeline(for: s2), "Least recently used inactive timeline should be evicted")
        XCTAssertNotNil(store.timeline(for: s3))
    }

    // MARK: - 9. SessionStore: selectionOverride pruning, Mac-side change, offline history phase

    @MainActor
    func testSessionStoreSelectionOverridesAndOfflineHistoryPhase() async {
        let store = RemoteSessionStore()
        let sessionA = UUID()
        let sessionB = UUID()
        let workspaceID = UUID().uuidString

        let snap1 = RemoteSnapshot(
            desktop: .init(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: .init(state: .connected),
            authorization: .init(defaultLevel: .control),
            sessions: [
                .init(sessionID: sessionA, workspaceID: workspaceID, agent: "codex", model: "model-1", runState: .idle, isLive: true),
                .init(sessionID: sessionB, workspaceID: workspaceID, agent: "codex", model: "model-1", runState: .idle, isLive: true)
            ],
            eventCursor: 1
        )
        store.applySnapshot(snap1, knownTranscriptRevisions: [:])
        XCTAssertEqual(store.authority, .control)
        XCTAssertEqual(store.session(id: sessionA)?.model, "model-1")

        // Apply phone-side overrides for both sessions.
        store.setSelectionOverride(.init(agentID: "codex", modelID: "phone-pick"), for: sessionA)
        store.setSelectionOverride(.init(agentID: "codex", modelID: "phone-pick"), for: sessionB)
        XCTAssertEqual(store.session(id: sessionA)?.model, "phone-pick")

        // Snapshot 2: sessionA changes model on Mac to "mac-pick", sessionB is deleted.
        let snap2 = RemoteSnapshot(
            desktop: .init(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: .init(state: .connected),
            authorization: .init(defaultLevel: .respond),
            sessions: [
                .init(sessionID: sessionA, workspaceID: workspaceID, agent: "codex", model: "mac-pick", runState: .idle, isLive: true)
            ],
            eventCursor: 2
        )
        store.applySnapshot(snap2, knownTranscriptRevisions: [:])

        XCTAssertEqual(store.authority, .respond)
        XCTAssertNil(store.selectionOverridesBySessionID[sessionA], "Mac-side model change must clear stale phone override")
        XCTAssertEqual(store.session(id: sessionA)?.model, "mac-pick")
        XCTAssertNil(store.selectionOverridesBySessionID[sessionB], "Deleted session override must be pruned")

        // Offline history phase transition: `.loading` transitions out of `.loading` on disconnect.
        let transport = MockCandidateTransport()
        transport.onHistory = { _ in
            try await Task.sleep(for: .seconds(10))
            return RemoteHistoryPage(entries: [])
        }
        store.selectHistoryWorkspace(workspaceID, gateway: transport, onReconnectNeeded: {})
        XCTAssertEqual(store.workspaceHistory[workspaceID]?.phase, .loading)
        _ = store.handleDisconnect()
        XCTAssertEqual(store.workspaceHistory[workspaceID]?.phase, .failed)
    }

    // MARK: - 10. Diagnostics only auto-refreshed when Settings is open

    @MainActor
    func testRefreshDiagnosticsIfSettingsOpenRespectsPresentationFlag() async {
        let credential = makeCredential()
        let store = InMemoryCredentialStore(record: .paired(credential))
        let transport = MockCandidateTransport()
        var diagnosticsCalls = 0
        transport.onDiagnostics = {
            diagnosticsCalls += 1
            return RemoteDiagnostics(gatewayState: "running", pairedDevice: true)
        }

        let model = makeModel(store: store, open: { _, _, _, _ in transport })
        defer { model.disconnect() }
        await waitUntil { model.connectionState == .connected }

        // Connected with Settings closed -> zero diagnostics RPCs!
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(diagnosticsCalls, 0)

        model.isSettingsPresented = true
        model.refreshDiagnosticsIfSettingsOpen()
        await waitUntil { diagnosticsCalls == 1 }
        XCTAssertEqual(diagnosticsCalls, 1)
    }

    // MARK: - 11. RemoteNavigationCoordinator: voice launch, pending session, size class, workflow, lineage

    @MainActor
    func testNavigationCoordinatorRouteVoiceLaunchClosesDrawerAndDismissesSheetBeforeVoice() {
        let coordinator = RemoteNavigationCoordinator()
        let voice = RemoteWorkspaceVoiceController()
        let model = makeModel(store: InMemoryCredentialStore(record: nil), open: { _, _, _, _ in throw MockFault.unexpected })
        defer { model.disconnect() }
        let workspace = RemoteWorkspaceSummary(workspaceID: UUID().uuidString, name: "App", isOpen: true)

        // With drawer open and no active sheet: closes drawer and presents `.voice`.
        coordinator.drawerIsOpen = true
        voice.requestLaunch()
        coordinator.routeVoiceLaunch(
            connectionState: .connected,
            voice: voice,
            model: model,
            selectedWorkspace: workspace,
            usesSplitView: false,
            reduceMotion: true
        )
        XCTAssertFalse(coordinator.drawerIsOpen)
        XCTAssertEqual(coordinator.activeSheet, .voice)

        // With another active sheet and drawer open: closes drawer and dismisses current sheet
        // before presenting `.voice` once dismiss completes.
        coordinator.activeSheet = .settings
        coordinator.drawerIsOpen = true
        voice.requestLaunch()
        coordinator.routeVoiceLaunch(
            connectionState: .connected,
            voice: voice,
            model: model,
            selectedWorkspace: workspace,
            usesSplitView: false,
            reduceMotion: true
        )
        XCTAssertFalse(coordinator.drawerIsOpen)
        XCTAssertNil(coordinator.activeSheet, "Existing sheet must be dismissed before presenting .voice")

        coordinator.completePendingPresentationAfterDismiss(
            connectionState: .connected,
            voice: voice,
            model: model,
            selectedWorkspace: workspace
        )
        XCTAssertEqual(coordinator.activeSheet, .voice)
    }

    @MainActor
    func testNavigationCoordinatorRoutePendingSessionWaitsForHistoryBeforeConsuming() async {
        let coordinator = RemoteNavigationCoordinator()
        let sessionStore = RemoteSessionStore()
        let notificationManager = RemoteNotificationManager(defaults: nil, bridge: RemoteNotificationBridge())
        let workspaceA = UUID()
        let workspaceB = UUID()
        let targetSessionID = UUID()

        let snapshot = RemoteSnapshot(
            desktop: .init(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: .init(state: .connected),
            authorization: .init(defaultLevel: .control),
            workspaces: [
                .init(workspaceID: workspaceA.uuidString, name: "Workspace A", isOpen: true),
                .init(workspaceID: workspaceB.uuidString, name: "Workspace B", isOpen: true)
            ],
            sessions: [
                .init(sessionID: targetSessionID, workspaceID: workspaceB.uuidString, runState: .completed, isLive: false)
            ],
            eventCursor: 1
        )
        sessionStore.applySnapshot(snapshot, knownTranscriptRevisions: [:])
        notificationManager.setPendingSessionID(targetSessionID)

        var selectedWorkspaceID: String? = workspaceA.uuidString

        // Before target workspace history loads: switches workspace without consuming pendingSessionID.
        coordinator.routePendingSessionIfResolvable(
            connectionState: .connected,
            sessionStore: sessionStore,
            notificationManager: notificationManager,
            selectedWorkspaceID: &selectedWorkspaceID,
            usesSplitView: false,
            reduceMotion: true
        )
        XCTAssertEqual(selectedWorkspaceID, workspaceB.uuidString)
        XCTAssertEqual(notificationManager.pendingSessionID, targetSessionID)
        XCTAssertNil(coordinator.selectedSessionID)

        // While target workspace history is loading: still does not consume pendingSessionID.
        let transport = MockCandidateTransport()
        var resumeHistory: CheckedContinuation<RemoteHistoryPage, Error>?
        transport.onHistory = { _ in
            try await withCheckedThrowingContinuation { resumeHistory = $0 }
        }
        sessionStore.selectHistoryWorkspace(workspaceB.uuidString, gateway: transport, onReconnectNeeded: {})
        await waitUntil { resumeHistory != nil }
        XCTAssertEqual(sessionStore.workspaceHistory[workspaceB.uuidString]?.phase, .loading)

        coordinator.routePendingSessionIfResolvable(
            connectionState: .connected,
            sessionStore: sessionStore,
            notificationManager: notificationManager,
            selectedWorkspaceID: &selectedWorkspaceID,
            usesSplitView: false,
            reduceMotion: true
        )
        XCTAssertEqual(notificationManager.pendingSessionID, targetSessionID)
        XCTAssertNil(coordinator.selectedSessionID)

        // Once history finishes loading with the target session: selects it and consumes pendingSessionID.
        resumeHistory?.resume(returning: RemoteHistoryPage(
            entries: [
                RemoteHistoryEntry(
                    id: targetSessionID,
                    workspaceID: workspaceB.uuidString,
                    sessionName: "Target chat",
                    lastActivityAt: Date(timeIntervalSince1970: 100)
                )
            ],
            hasMore: false,
            workspaceID: workspaceB
        ))
        await waitUntil { sessionStore.workspaceHistory[workspaceB.uuidString]?.phase == .loaded }

        coordinator.routePendingSessionIfResolvable(
            connectionState: .connected,
            sessionStore: sessionStore,
            notificationManager: notificationManager,
            selectedWorkspaceID: &selectedWorkspaceID,
            usesSplitView: false,
            reduceMotion: true
        )
        XCTAssertEqual(coordinator.selectedSessionID, targetSessionID)
        XCTAssertNil(notificationManager.pendingSessionID)
    }

    @MainActor
    func testNavigationCoordinatorSizeClassChangesAndWorkflowLaunchReconciliation() {
        let coordinator = RemoteNavigationCoordinator()

        coordinator.activeSheet = .chatDetails
        coordinator.handleHorizontalSizeClassChange(from: .compact, to: .regular)
        XCTAssertNil(coordinator.activeSheet, "Transitioning .compact -> .regular must dismiss .chatDetails sheet")

        coordinator.activeSheet = .settings
        coordinator.handleHorizontalSizeClassChange(from: .compact, to: .regular)
        XCTAssertEqual(coordinator.activeSheet, .settings)

        coordinator.showingInspector = true
        coordinator.handleHorizontalSizeClassChange(from: .regular, to: .compact)
        XCTAssertFalse(coordinator.showingInspector, "Transitioning to .compact must clear inline inspector")

        coordinator.showingWorkflowLaunch = true
        coordinator.reconcileWorkflowLaunch(hasSelectedWorkspace: true)
        XCTAssertTrue(coordinator.showingWorkflowLaunch)
        coordinator.reconcileWorkflowLaunch(hasSelectedWorkspace: false)
        XCTAssertFalse(coordinator.showingWorkflowLaunch, "Clearing selectedWorkspace must dismiss workflow launch")
    }

    @MainActor
    func testNavigationCoordinatorCrossWorkspaceSelectSessionPreservesPendingLineageWhileHistoryLoads() async {
        let coordinator = RemoteNavigationCoordinator()
        let sessionStore = RemoteSessionStore()
        let notificationManager = RemoteNotificationManager(defaults: nil, bridge: RemoteNotificationBridge())
        let workspaceA = UUID()
        let workspaceB = UUID()
        let lineageSessionID = UUID()

        let snapshot = RemoteSnapshot(
            desktop: .init(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: .init(state: .connected),
            authorization: .init(defaultLevel: .control),
            workspaces: [
                .init(workspaceID: workspaceA.uuidString, name: "Workspace A", isOpen: true),
                .init(workspaceID: workspaceB.uuidString, name: "Workspace B", isOpen: true)
            ],
            eventCursor: 1
        )
        sessionStore.applySnapshot(snapshot, knownTranscriptRevisions: [:])

        var selectedWorkspaceID: String? = workspaceA.uuidString
        coordinator.selectSession(
            id: lineageSessionID,
            preferredWorkspaceID: workspaceB.uuidString,
            sessionStore: sessionStore,
            selectedWorkspaceID: &selectedWorkspaceID,
            usesSplitView: false,
            reduceMotion: true
        )
        XCTAssertEqual(selectedWorkspaceID, workspaceB.uuidString)
        XCTAssertEqual(coordinator.selectedSessionID, lineageSessionID)

        let transport = MockCandidateTransport()
        var resumeHistory: CheckedContinuation<RemoteHistoryPage, Error>?
        transport.onHistory = { _ in
            try await withCheckedThrowingContinuation { resumeHistory = $0 }
        }
        sessionStore.selectHistoryWorkspace(workspaceB.uuidString, gateway: transport, onReconnectNeeded: {})
        await waitUntil { resumeHistory != nil }

        // Synchronizing selection while target workspace history is loading must preserve the lineage session.
        coordinator.synchronizeSelection(
            connectionState: .connected,
            sessionStore: sessionStore,
            notificationManager: notificationManager,
            selectedWorkspaceID: &selectedWorkspaceID
        )
        XCTAssertEqual(coordinator.selectedSessionID, lineageSessionID)

        resumeHistory?.resume(returning: RemoteHistoryPage(
            entries: [
                RemoteHistoryEntry(
                    id: lineageSessionID,
                    workspaceID: workspaceB.uuidString,
                    sessionName: "Child session",
                    lastActivityAt: Date(timeIntervalSince1970: 200)
                )
            ],
            hasMore: false,
            workspaceID: workspaceB
        ))
        await waitUntil { sessionStore.workspaceHistory[workspaceB.uuidString]?.phase == .loaded }

        coordinator.synchronizeSelection(
            connectionState: .connected,
            sessionStore: sessionStore,
            notificationManager: notificationManager,
            selectedWorkspaceID: &selectedWorkspaceID
        )
        XCTAssertEqual(coordinator.selectedSessionID, lineageSessionID)
    }

    // MARK: - 12. RemoteWorkspaceHistory.loadPage overlap tail preservation

    func testWorkspaceHistoryLoadPageOverlapPreservesFullyLoadedTail() async throws {
        let workspaceID = UUID()
        let entries150 = (1 ... 150).map { index in
            RemoteHistoryEntry(
                id: uuid(index),
                workspaceID: workspaceID.uuidString,
                sessionName: "Chat \(index)",
                lastActivityAt: Date(timeIntervalSince1970: TimeInterval(1000 - index))
            )
        }
        let existing = RemoteWorkspaceHistory(
            entries: entries150,
            phase: .loaded,
            nextCursor: nil,
            hasMore: false
        )

        let firstPageEntries = Array(entries150.prefix(100))
        let pageOneCursor = RemoteHistoryCursor(
            lastActivityAt: firstPageEntries.last!.lastActivityAt,
            sessionID: firstPageEntries.last!.id
        )

        let refreshed = try await RemoteWorkspaceHistory.loadPage(
            workspaceID: workspaceID,
            before: nil,
            existing: existing,
            limit: 100
        ) { request in
            XCTAssertNil(request.before)
            return RemoteHistoryPage(
                entries: firstPageEntries,
                hasMore: true,
                workspaceID: workspaceID,
                olderCursor: pageOneCursor
            )
        }

        XCTAssertEqual(refreshed.entries.count, 150)
        XCTAssertEqual(refreshed.phase, .loaded)
        XCTAssertFalse(refreshed.hasMore, "Overlapping page 1 refresh must preserve existing.hasMore == false")
        XCTAssertNil(refreshed.nextCursor, "Overlapping page 1 refresh must preserve existing.nextCursor == nil")
    }

    // MARK: - 13. RemoteTranscriptStore task-slot superseding & cancelAllTasks

    @MainActor
    func testTranscriptStoreSupersededTasksDoNotClobberNewerTaskSlots() async {
        let store = RemoteTranscriptStore()
        let sessionID = UUID()
        let transport = MockCandidateTransport()

        var continuations: [CheckedContinuation<RemoteTranscriptPage, Error>] = []
        transport.onRecentTranscript = { _, _ in
            try await withCheckedThrowingContinuation { continuations.append($0) }
        }

        // 1. Overlapping `.initial` tasks: superseded task 1's defer must not wipe task 2's slot.
        store.loadTranscript(
            for: sessionID,
            gateway: transport,
            visibleSessionID: sessionID,
            onAcknowledge: { _ in },
            onReconnectNeeded: {},
            onError: { _ in }
        )
        await waitUntil { continuations.count == 1 }

        store.loadTranscript(
            for: sessionID,
            gateway: transport,
            visibleSessionID: sessionID,
            onAcknowledge: { _ in },
            onReconnectNeeded: {},
            onError: { _ in }
        )
        await waitUntil { continuations.count == 2 }

        continuations[0].resume(throwing: CancellationError())
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(
            store.hasActiveTask(for: sessionID, kind: .initial),
            "Cancelled earlier initial task defer must not clobber superseding task slot"
        )

        continuations[1].resume(returning: RemoteTranscriptPage(
            sessionID: sessionID,
            items: [transcriptItem(index: 5)],
            pagingMode: .recentBackward,
            olderCursor: transcriptCursor(index: 5),
            hasOlder: true,
            transcriptRevision: 5
        ))
        await waitUntil { !store.hasActiveTask(for: sessionID, kind: .initial) }
        XCTAssertEqual(store.transcriptItems(for: sessionID).map(\.sequenceIndex), [5])

        // 2. Overlapping `.older` tasks: superseded task 1's defer must not wipe task 2's slot.
        continuations.removeAll()
        store.loadMoreTranscript(for: sessionID, gateway: transport, visibleSessionID: sessionID, onError: { _ in })
        await waitUntil { continuations.count == 1 }

        store.loadMoreTranscript(for: sessionID, gateway: transport, visibleSessionID: sessionID, onError: { _ in })
        await waitUntil { continuations.count == 2 }

        continuations[0].resume(throwing: CancellationError())
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(
            store.hasActiveTask(for: sessionID, kind: .older),
            "Cancelled earlier older task defer must not clobber superseding task slot"
        )

        continuations[1].resume(returning: RemoteTranscriptPage(
            sessionID: sessionID,
            items: [transcriptItem(index: 4)],
            pagingMode: .recentBackward,
            olderCursor: transcriptCursor(index: 4),
            hasOlder: false,
            transcriptRevision: 5
        ))
        await waitUntil { !store.hasActiveTask(for: sessionID, kind: .older) }
        XCTAssertEqual(store.transcriptItems(for: sessionID).map(\.sequenceIndex), [4, 5])

        // 3. Overlapping `.latest` tasks: superseded task 1's defer must not wipe task 2's slot.
        continuations.removeAll()
        store.refreshLatestTranscript(
            for: sessionID,
            revision: 6,
            gateway: transport,
            visibleSessionID: sessionID,
            onError: { _ in }
        )
        await waitUntil { continuations.count == 1 }

        store.refreshLatestTranscript(
            for: sessionID,
            revision: 7,
            gateway: transport,
            visibleSessionID: sessionID,
            onError: { _ in }
        )
        await waitUntil { continuations.count == 2 }

        continuations[0].resume(throwing: CancellationError())
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(
            store.hasActiveTask(for: sessionID, kind: .latest),
            "Cancelled earlier latest task defer must not clobber superseding task slot"
        )

        continuations[1].resume(returning: RemoteTranscriptPage(
            sessionID: sessionID,
            items: [transcriptItem(index: 5), transcriptItem(index: 6), transcriptItem(index: 7)],
            pagingMode: .recentBackward,
            olderCursor: transcriptCursor(index: 5),
            hasOlder: true,
            transcriptRevision: 7
        ))
        await waitUntil { !store.hasActiveTask(for: sessionID, kind: .latest) }
        XCTAssertEqual(store.transcriptItems(for: sessionID).map(\.sequenceIndex), [4, 5, 6, 7])
    }

    @MainActor
    func testTranscriptStoreCancelAllTasksResetsInFlightLoadingStatesToIdle() async {
        let store = RemoteTranscriptStore()
        let sInitial = UUID()
        let sLatest = UUID()
        let sOlder = UUID()
        let transport = MockCandidateTransport()
        transport.onRecentTranscript = { _, _ in
            try await Task.sleep(for: .seconds(10))
            return RemoteTranscriptPage(sessionID: sInitial, items: [])
        }

        store.loadTranscript(
            for: sInitial,
            gateway: transport,
            visibleSessionID: sInitial,
            onAcknowledge: { _ in },
            onReconnectNeeded: {},
            onError: { _ in }
        )
        store.refreshLatestTranscript(
            for: sLatest,
            revision: 5,
            gateway: transport,
            visibleSessionID: sLatest,
            onError: { _ in }
        )
        store.applyTranscriptPage(
            RemoteTranscriptPage(
                sessionID: sOlder,
                items: [transcriptItem(index: 5)],
                pagingMode: .recentBackward,
                olderCursor: transcriptCursor(index: 5),
                hasOlder: true,
                transcriptRevision: 5
            ),
            kind: .initial,
            generation: 0,
            for: sOlder,
            visibleSessionID: sOlder
        )
        store.loadMoreTranscript(for: sOlder, gateway: transport, visibleSessionID: sOlder, onError: { _ in })

        XCTAssertEqual(store.timeline(for: sInitial)?.initialLoadState, .loading)
        XCTAssertEqual(store.timeline(for: sLatest)?.latestRefreshState, .loading)
        XCTAssertEqual(store.timeline(for: sOlder)?.olderPageState, .loading)

        store.cancelAllTasks()

        XCTAssertEqual(store.timeline(for: sInitial)?.initialLoadState, .idle)
        XCTAssertEqual(store.timeline(for: sLatest)?.latestRefreshState, .idle)
        XCTAssertEqual(store.timeline(for: sOlder)?.olderPageState, .idle)
        XCTAssertFalse(store.hasActiveTask(for: sInitial, kind: .initial))
        XCTAssertFalse(store.hasActiveTask(for: sLatest, kind: .latest))
        XCTAssertFalse(store.hasActiveTask(for: sOlder, kind: .older))

        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.timeline(for: sInitial)?.initialLoadState, .idle)
        XCTAssertEqual(store.timeline(for: sLatest)?.latestRefreshState, .idle)
        XCTAssertEqual(store.timeline(for: sOlder)?.olderPageState, .idle)
    }

    // MARK: - 14. RemoteCommandDispatcher cancellation on reset()

    @MainActor
    func testCommandDispatcherResetCancelsInFlightCommandWithoutRecordingFailure() async {
        let dispatcher = RemoteCommandDispatcher()
        let transport = MockCandidateTransport()
        var resumeCommand: CheckedContinuation<RemoteCommandResponse, Error>?
        transport.onCommand = { _ in
            try await withCheckedThrowingContinuation { resumeCommand = $0 }
        }

        var recordedDraftCompletions: [RemoteCommandCompletion] = []
        var presentedErrors: [String] = []
        dispatcher.configure(environment: .init(
            currentGateway: { transport },
            supportsAttachments: { true },
            currentSessionRevision: { _ in nil },
            currentPendingInteractionID: { _ in nil },
            refreshSnapshot: {},
            refreshChatList: {},
            refreshLatestTranscript: { _, _ in },
            refreshDiagnosticsIfSettingsOpen: {},
            recordSelectionOverride: { _, _ in },
            rememberModelShortcut: { _ in },
            recordProvisionalRoute: { _ in },
            recordNotificationsRegistered: { _ in },
            recordDraftCompletion: { recordedDraftCompletions.append($0) },
            presentError: { presentedErrors.append($0) },
            clearTransientError: {}
        ))

        let commandID = dispatcher.sendCommand(RemoteCommandRequest(
            operation: .followUp,
            workspaceID: UUID().uuidString,
            sessionID: UUID(),
            message: "Hello"
        ))
        await waitUntil { resumeCommand != nil }
        XCTAssertTrue(dispatcher.isCommandInFlight(commandID))

        dispatcher.reset()
        // Even if the underlying transport throws a non-cancellation error after reset() cancels the task,
        // the Task.isCancelled guard must prevent recording `.failed`.
        resumeCommand?.resume(throwing: MockFault.disconnected)
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertNil(dispatcher.lastCommandCompletion)
        XCTAssertTrue(dispatcher.commandActivity.completions.isEmpty)
        XCTAssertFalse(dispatcher.isCommandInFlight)
        XCTAssertTrue(recordedDraftCompletions.isEmpty)
        XCTAssertTrue(presentedErrors.isEmpty)
    }

    @MainActor
    func testVoiceContinuationOnlyTargetsTheMacResultTheUserSaw() async throws {
        let transport = MockCandidateTransport()
        let workspace = RemoteWorkspaceSummary(workspaceID: UUID().uuidString, name: "Test", isOpen: true)
        let scope = try XCTUnwrap(RemoteWorkspaceVoiceController.Scope(workspace))
        transport.snapshotQueue = [.init(
            desktop: .init(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: .init(state: .connected),
            authorization: .init(defaultLevel: .control),
            workspaces: [workspace],
            agentCatalogMetadata: .init(supportsWorkspaceVoice: true, supportsWorkspaceVoiceRecovery: true)
        )]
        let model = makeModel(store: InMemoryCredentialStore(record: .paired(makeCredential())), open: { _, _, _, _ in transport })
        defer { model.disconnect() }
        await waitUntil { model.connectionState == .connected }

        let voice = RemoteWorkspaceVoiceController()
        var saved: RemoteWorkspaceVoiceRecovery?
        var actions: [RemoteWorkspaceVoiceRequest.Action] = []
        transport.onVoice = { request in
            actions.append(request.action)
            XCTAssertEqual(request.workspaceID, scope.id)
            return .init(callID: request.callID, workspaceID: request.workspaceID, phase: .ended, recovery: saved)
        }
        await voice.loadRecovery(in: scope, model: model)
        XCTAssertNil(voice.recovery)
        let original = RemoteWorkspaceVoiceRecovery(id: UUID(), updatedAt: Date())
        saved = original
        await voice.loadRecovery(in: scope, model: model)
        XCTAssertEqual(voice.recovery, original)

        // A different conversation was saved after the toggle appeared.
        saved = .init(id: UUID(), updatedAt: Date())
        voice.start(in: scope, model: model, resume: original.id)
        await waitUntil { !voice.isInCall }
        XCTAssertEqual(voice.recovery, saved)
        XCTAssertEqual(actions, [.recovery, .recovery, .recovery])

        voice.start(in: scope, model: model, offerContinuation: true)
        await waitUntil { !voice.isInCall }
        XCTAssertEqual(voice.recovery, saved)
        XCTAssertEqual(actions, [.recovery, .recovery, .recovery, .recovery])

        saved = nil
        await voice.loadRecovery(in: scope, model: model)
        XCTAssertNil(voice.recovery)
        XCTAssertNil(voice.recoveryError)
    }

    @MainActor
    func testCarPlayAndPhoneKeepOneConnectionUntilBothScenesLeave() {
        let model = makeModel(store: InMemoryCredentialStore(record: nil), open: { _, _, _, _ in
            throw MockFault.unexpected
        })
        defer { model.disconnect() }
        model.setSceneActive(false)
        XCTAssertFalse(model.connectionSupervisor.shouldMaintainConnection)
        model.setCarPlaySceneActive(true)
        model.setSceneActive(false)
        XCTAssertTrue(model.connectionSupervisor.shouldMaintainConnection)
        model.setSceneActive(true)
        model.setCarPlaySceneActive(false)
        XCTAssertTrue(model.connectionSupervisor.shouldMaintainConnection)
        model.setSceneActive(false)
        XCTAssertFalse(model.connectionSupervisor.shouldMaintainConnection)
    }

    // MARK: - Helpers

    @MainActor
    private func makeModel(
        store: InMemoryCredentialStore,
        open: @escaping (StoredRemoteCredential, Data, UInt64, inout RemoteReconnectDiagnostics.Attempt) async throws -> any RemoteConnectionCandidate
    ) -> RemoteAppModel {
        RemoteAppModel(
            credentialStore: store,
            irohIdentityStore: .init(
                read: { Data(repeating: 1, count: 32) },
                write: { _ in },
                delete: {},
                generate: { Data(repeating: 1, count: 32) }
            ),
            connectionFactory: .init(
                prepare: { _, _, _, _, _ in throw MockFault.unexpected },
                open: open
            ),
            monitorNetwork: false,
            modelShortcutDefaults: nil,
            reconnectHistoryDefaults: nil,
            notificationDefaults: nil,
            notificationBridge: RemoteNotificationBridge()
        )
    }

    private func makeAttempt() -> StoredRemotePairingAttempt {
        let endpoint = RemoteIrohEndpointAddress(
            endpointID: String(repeating: "a", count: 64),
            directAddresses: ["192.0.2.1:4433"],
            relayURL: "https://relay.example",
            transportAddressJSON: "{}"
        )
        return StoredRemotePairingAttempt(
            id: UUID(),
            advertisement: RemoteIrohPairingAdvertisement(
                desktopInstanceID: "desktop",
                server: endpoint,
                oneTimeSecret: "secret",
                expiresAt: Date().addingTimeInterval(300),
                requiresPairingConfirmation: true
            ),
            localEndpointID: String(repeating: "b", count: 64)
        )
    }

    private func makeCredential(from attempt: StoredRemotePairingAttempt? = nil) -> StoredRemoteCredential {
        let a = attempt ?? makeAttempt()
        return StoredRemoteCredential(
            desktopInstanceID: "desktop",
            deviceID: "phone",
            credential: "test-bearer",
            irohBinding: .init(
                expectedDesktopEndpointID: a.advertisement.server.endpointID,
                localMobileEndpointID: a.localEndpointID,
                serverAddress: a.advertisement.server
            )
        )
    }

    private func makeSnapshot(cursor: UInt64, epoch: UUID?) -> RemoteSnapshot {
        RemoteSnapshot(
            desktop: .init(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: .init(state: .connected),
            authorization: .init(defaultLevel: .control),
            eventCursor: cursor,
            transcriptRevisionEpoch: epoch
        )
    }

    private func transcriptItem(index: Int) -> RemoteTranscriptItem {
        RemoteTranscriptItem(
            id: uuid(index),
            turnID: uuid(index + 1000),
            timestamp: Date(timeIntervalSince1970: TimeInterval(index)),
            sequenceIndex: index,
            kind: .activity,
            semanticKind: .assistantPreamble,
            role: "assistant",
            text: "item \(index)"
        )
    }

    private func transcriptCursor(index: Int) -> RemoteTranscriptCursor {
        RemoteTranscriptCursor(
            sequenceIndex: index,
            timestamp: Date(timeIntervalSince1970: TimeInterval(index)),
            itemID: uuid(index)
        )
    }

    private func uuid(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: () -> Bool
    ) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), .now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}

private enum MockFault: Error {
    case unexpected
    case disconnected
}

private final class InMemoryCredentialStore: RemoteCredentialStoring {
    var record: StoredRemotePairing?
    var failNextDelete = false

    init(record: StoredRemotePairing?) {
        self.record = record
    }

    func load() throws -> StoredRemotePairing? { record }
    func save(_ pairing: StoredRemotePairing) throws { record = pairing }
    func delete() throws {
        if failNextDelete {
            failNextDelete = false
            throw RemoteCredentialStoreError.keychain(errSecInteractionNotAllowed)
        }
        record = nil
    }
}

private final class MockCandidateTransport: RemoteConnectionCandidate {
    var snapshotQueue: [RemoteSnapshot] = []
    var onVoice: ((RemoteWorkspaceVoiceRequest) -> RemoteWorkspaceVoiceStatus)?

    func workspaceVoice(_ request: RemoteWorkspaceVoiceRequest) async throws -> RemoteWorkspaceVoiceStatus {
        guard let onVoice else { throw MockFault.unexpected }
        return onVoice(request)
    }

    var onConfirm: (@MainActor (UUID) throws -> Void)?
    var onUnpair: (() -> Void)?
    var onUnpairAsync: (() async throws -> Void)?
    var onDiagnostics: (() -> RemoteDiagnostics)?
    var onCommand: ((RemoteCommandRequest) async throws -> RemoteCommandResponse)?
    var onHistory: ((RemoteHistoryRPCRequest) async throws -> RemoteHistoryPage)?
    var onRecentTranscript: ((UUID, RemoteTranscriptCursor?) async throws -> RemoteTranscriptPage)?

    private(set) var confirmations: [UUID] = []
    private(set) var wasClosed = false
    private var eventsContinuation: AsyncThrowingStream<RemoteEvent, Error>.Continuation?

    func confirmPairing(attemptID: UUID) async throws {
        confirmations.append(attemptID)
        try await onConfirm?(attemptID)
    }

    func authenticate() async throws {}

    func firstSnapshot(diagnostics: inout RemoteReconnectDiagnostics.Attempt) async throws -> RemoteSnapshot {
        try await snapshot()
    }

    func snapshot() async throws -> RemoteSnapshot {
        if !snapshotQueue.isEmpty {
            return snapshotQueue.removeFirst()
        }
        return RemoteSnapshot(
            desktop: .init(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: .init(state: .connected),
            authorization: .init(defaultLevel: .control),
            eventCursor: 0
        )
    }

    func events(after cursor: UInt64) -> AsyncThrowingStream<RemoteEvent, Error> {
        AsyncThrowingStream { eventsContinuation = $0 }
    }

    func close() {
        wasClosed = true
        eventsContinuation?.finish()
    }

    func unpair() async throws {
        onUnpair?()
        if let onUnpairAsync {
            try await onUnpairAsync()
        }
    }

    func diagnostics() async throws -> RemoteDiagnostics {
        onDiagnostics?() ?? .init(gatewayState: "running", pairedDevice: true)
    }

    func workspaces() async throws -> [RemoteWorkspaceSummary] { [] }
    func sessions() async throws -> [RemoteSessionSummary] { [] }
    func agents() async throws -> [RemoteAgentDescriptor] { [] }
    func workflows() async throws -> [RemoteWorkflowDescriptor] { [] }
    func contextBuilder(_ request: RemoteCommandRequest) async throws -> RemoteCommandResponse { throw MockFault.disconnected }
    func command(_ request: RemoteCommandRequest) async throws -> RemoteCommandResponse {
        if let onCommand { return try await onCommand(request) }
        throw MockFault.disconnected
    }

    func history(_ request: RemoteHistoryRPCRequest) async throws -> RemoteHistoryPage {
        if let onHistory { return try await onHistory(request) }
        throw MockFault.disconnected
    }

    func imageAttachment(_ request: RemoteImageAttachmentRequest) async throws -> RemoteImageAttachmentChunk {
        throw MockFault.disconnected
    }

    func transcript(
        sessionID: UUID, afterSequenceIndex: Int?, itemID: UUID?, limit: Int, includeDetails: Bool
    ) async throws -> RemoteTranscriptPage {
        throw MockFault.disconnected
    }

    func recentTranscript(
        sessionID: UUID, before cursor: RemoteTranscriptCursor?, limit: Int
    ) async throws -> RemoteTranscriptPage {
        if let onRecentTranscript { return try await onRecentTranscript(sessionID, cursor) }
        throw MockFault.disconnected
    }
}

import CryptoKit
import XCTest
@testable import RepoPromptRemoteProtocol

final class RemoteContractTests: XCTestCase {
    func testWorkspaceVoiceStartOmitsPresetAndAcceptsLegacyPhones() throws {
        let start = RemoteWorkspaceVoiceRequest(
            action: .start, callID: UUID(), workspaceID: UUID(), offerSDP: "v=0\r\n"
        )
        XCTAssertTrue(start.isValid)
        let data = try JSONEncoder().encode(start)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(legacy["voice"])
        legacy["voice"] = "juniper"
        let decoded = try JSONDecoder().decode(
            RemoteWorkspaceVoiceRequest.self, from: JSONSerialization.data(withJSONObject: legacy)
        )
        XCTAssertTrue(decoded.isValid)
        XCTAssertEqual(decoded.voice, .juniper)
        XCTAssertEqual(decoded.offerSDP, start.offerSDP)
        XCTAssertEqual(decoded.callID, start.callID)
    }

    func testMacOnlyInteractionReasonIsOptionalForOlderClientsAndGateways() throws {
        struct LegacyInteraction: Codable, Equatable {
            let id: String
            let kind: RemoteInteractionKind
            let title: String?
            let prompt: String?
            let requiresSecureEntry: Bool
            let createdAt: Date
        }
        let legacy = LegacyInteraction(
            id: UUID().uuidString, kind: .approval, title: "Approval", prompt: "Review request",
            requiresSecureEntry: false, createdAt: Date(timeIntervalSince1970: 100)
        )
        let decoded = try JSONDecoder().decode(
            RemoteInteractionSummary.self, from: JSONEncoder().encode(legacy)
        )
        XCTAssertNil(decoded.responseUnavailableReason)
        XCTAssertNil(decoded.questionnaire)
        let current = RemoteInteractionSummary(
            id: legacy.id, kind: legacy.kind, title: legacy.title, prompt: legacy.prompt,
            responseUnavailableReason: "Review hook trust on your Mac.", createdAt: legacy.createdAt
        )
        let data = try JSONEncoder().encode(current)
        XCTAssertEqual(try JSONDecoder().decode(RemoteInteractionSummary.self, from: data), current)
        XCTAssertEqual(try JSONDecoder().decode(LegacyInteraction.self, from: data), legacy)
    }

    func testQuestionnaireAndTransientAnswersUseSeparateWirePayloads() throws {
        let field = RemoteQuestionField(
            id: "code", header: "Code", prompt: "Enter your code",
            isSecret: true, allowsCustom: true
        )
        let interaction = RemoteInteractionSummary(
            id: UUID().uuidString, kind: .secretInput, requiresSecureEntry: true,
            questionnaire: RemoteQuestionnaire(context: "Verification", questions: [field])
        )
        let command = RemoteCommandRequest(
            operation: .respond, interactionID: UUID(uuidString: interaction.id),
            questionAnswers: [field.id: .init(text: "example-response")]
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let interactionData = try encoder.encode(interaction)
        XCTAssertEqual(try decoder.decode(RemoteInteractionSummary.self, from: interactionData), interaction)
        XCTAssertFalse(String(decoding: interactionData, as: UTF8.self).contains("example-response"))
        XCTAssertEqual(try decoder.decode(RemoteCommandRequest.self, from: encoder.encode(command)), command)
    }

    func testMultipartQuestionnaireOpensDespiteLegacyFallbackMessage() throws {
        struct PreviousClient: Decodable {
            let responseUnavailableReason: String?
        }

        let interaction = RemoteInteractionSummary(
            id: UUID().uuidString,
            kind: .question,
            questionnaire: .init(questions: [
                .init(id: "scope", prompt: "Choose a scope", allowsCustom: true),
                .init(id: "format", prompt: "Choose a format", allowsCustom: true)
            ])
        )
        let data = try JSONEncoder().encode(interaction)
        let previous = try JSONDecoder().decode(PreviousClient.self, from: data)
        let current = try JSONDecoder().decode(RemoteInteractionSummary.self, from: data)
        XCTAssertEqual(previous.responseUnavailableReason, "Answer this multi-part request on your Mac.")
        XCTAssertNil(current.responseUnavailableReason)
        XCTAssertEqual(current.questionnaire, interaction.questionnaire)
    }

    func testQuestionFieldChecksSelectionsCustomTextAndSkip() {
        let single = RemoteQuestionField(
            id: "choice", prompt: "Which option?", options: [.init(label: "First"), .init(label: "Second")],
            allowsCustom: true, allowsSkip: true
        )
        XCTAssertTrue(single.accepts(.init(selectedOptionIndices: [0])))
        XCTAssertTrue(single.accepts(.init(text: "Another option")))
        XCTAssertTrue(single.accepts(.init(skipped: true)))
        XCTAssertFalse(single.accepts(.init(selectedOptionIndices: [0], text: "Another option")))
        XCTAssertFalse(single.accepts(.init(selectedOptionIndices: [1, 0])))
        XCTAssertFalse(single.accepts(.init(selectedOptionIndices: [-1])))
        XCTAssertFalse(single.accepts(.init(text: "   ")))
        XCTAssertFalse(single.accepts(.init(selectedOptionIndices: [1], skipped: true)))

        let multiple = RemoteQuestionField(
            id: "choice", prompt: "Which options?", options: single.options,
            allowsMultiple: true, allowsCustom: true
        )
        XCTAssertTrue(multiple.accepts(.init(selectedOptionIndices: [1, 0], text: "Another option")))
        XCTAssertFalse(multiple.accepts(.init(selectedOptionIndices: [0, 0])))
        XCTAssertFalse(multiple.accepts(.init(skipped: true)))
    }

    func testStartRunRoundTripsInterviewOptInWithWorkflowAndModel() throws {
        let request = RemoteCommandRequest(
            operation: .startRun, message: "Draft a plan", agentID: "codexExec",
            modelID: "test-model", reasoningEffort: "high", workflowID: "plan",
            interviewFirst: true
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(RemoteCommandRequest.self, from: encoder.encode(request)), request)

        let standardStart = RemoteCommandRequest(operation: .startRun, message: "Draft a plan")
        let standardData = try encoder.encode(standardStart)
        XCTAssertNil(try decoder.decode(RemoteCommandRequest.self, from: standardData).interviewFirst)
    }

    func testProtocolCompatibilityAcceptsCurrentVersionOnly() {
        XCTAssertEqual(RemoteProtocol.minimumSupportedVersion, 1)
        XCTAssertEqual(RemoteProtocol.currentVersion, 1)
        XCTAssertEqual(RemoteProtocol.irohALPN, "repoprompt-remote/1")
        XCTAssertTrue(RemoteProtocol.supports(RemoteProtocol.currentVersion))
        XCTAssertFalse(RemoteProtocol.supports(RemoteProtocol.currentVersion + 1))
        XCTAssertFalse(RemoteProtocol.supports(RemoteProtocol.minimumSupportedVersion - 1))
    }

    func testAuthorizationUsesDesktopDefaultLevel() {
        let state = RemoteAuthorizationState(defaultLevel: .respond)

        XCTAssertEqual(state.effectiveLevel(), .respond)
        XCTAssertTrue(state.allows(.respond))
        XCTAssertFalse(state.allows(.control))
    }

    func testReplayBufferSequencesEventsAndRequestsSnapshotWhenCursorIsTooOld() async {
        let buffer = RemoteEventReplayBuffer(capacity: 2)
        let desktopID = "desktop-1"

        let first = await buffer.append(RemoteEvent(desktopInstanceID: desktopID, type: .sessionCreated))
        let second = await buffer.append(RemoteEvent(desktopInstanceID: desktopID, type: .runStarted))
        let third = await buffer.append(RemoteEvent(desktopInstanceID: desktopID, type: .runProgressed))

        XCTAssertEqual(first.sequence, 1)
        XCTAssertEqual(second.sequence, 2)
        XCTAssertEqual(third.sequence, 3)
        let latestCursor = await buffer.latestCursor()
        XCTAssertEqual(latestCursor, 3)

        let replay = await buffer.replay(after: 1, desktopInstanceID: desktopID)
        guard case let .events(events) = replay else {
            return XCTFail("Expected retained events")
        }
        XCTAssertEqual(events.map(\.sequence), [2, 3])

        let stale = await buffer.replay(after: 0, desktopInstanceID: desktopID)
        XCTAssertEqual(stale, .snapshotRequired)
    }

    func testDuplicateEventIDIsNotAppended() async {
        let buffer = RemoteEventReplayBuffer(capacity: 4)
        let eventID = UUID()
        let event = RemoteEvent(desktopInstanceID: "desktop-1", eventID: eventID, type: .catalogChanged)

        let first = await buffer.append(event)
        let duplicate = await buffer.append(event)

        XCTAssertEqual(first, duplicate)
        let latestCursor = await buffer.latestCursor()
        XCTAssertEqual(latestCursor, 1)
    }

    func testReplayBufferRemainsBoundedUnderManyEvents() async {
        let capacity = 128
        let buffer = RemoteEventReplayBuffer(capacity: capacity)
        for index in 0 ..< 5_000 {
            _ = await buffer.append(
                RemoteEvent(
                    desktopInstanceID: "desktop-1",
                    type: index.isMultiple(of: 2) ? .runProgressed : .sessionUpdated
                )
            )
        }

        let latestCursor = await buffer.latestCursor()
        XCTAssertEqual(latestCursor, 5_000)
        let retained = await buffer.replay(after: 4_872, desktopInstanceID: "desktop-1")
        guard case let .events(events) = retained else {
            return XCTFail("Expected the retained window to be replayable")
        }
        XCTAssertEqual(events.count, capacity)
        XCTAssertEqual(events.first?.sequence, 4_873)
        XCTAssertEqual(events.last?.sequence, 5_000)
        let stale = await buffer.replay(after: 4_871, desktopInstanceID: "desktop-1")
        XCTAssertEqual(stale, .snapshotRequired)
    }

    func testEventCoalescerKeepsLatestProjectionAndPreservesLifecycleEvents() {
        let sessionID = UUID()
        let firstProgress = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .runProgressed,
            sessionID: sessionID,
            payload: .text("first")
        )
        let latestProgress = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .runProgressed,
            sessionID: sessionID,
            payload: .text("latest")
        )
        let terminal = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .runCompleted,
            sessionID: sessionID
        )

        let result = RemoteEventCoalescer.coalesce([firstProgress, latestProgress, terminal])

        XCTAssertEqual(result, [latestProgress, terminal])
    }

    func testEventCoalescerCoalescesTranscriptRevisionsSeparatelyFromLifecycleEvents() {
        let sessionID = UUID()
        let runStarted = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .runStarted,
            sessionID: sessionID
        )
        let firstRevision = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .transcriptItemsAppended,
            sessionID: sessionID,
            payload: .text("41")
        )
        let interaction = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .interactionCreated,
            sessionID: sessionID
        )
        let latestRevision = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .transcriptItemsAppended,
            sessionID: sessionID,
            payload: .text("42")
        )
        let runCompleted = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .runCompleted,
            sessionID: sessionID
        )

        let result = RemoteEventCoalescer.coalesce([
            runStarted,
            firstRevision,
            interaction,
            latestRevision,
            runCompleted
        ])

        XCTAssertEqual(result, [runStarted, interaction, latestRevision, runCompleted])
    }

    func testEventCoalescerPreservesCausalAndMonotonicSequenceOrder() {
        let sessionID = UUID()
        let firstUpdate = RemoteEvent(
            desktopInstanceID: "desktop-1",
            sequence: 1,
            type: .sessionUpdated,
            sessionID: sessionID,
            payload: .text("working")
        )
        let runCompleted = RemoteEvent(
            desktopInstanceID: "desktop-1",
            sequence: 2,
            type: .runCompleted,
            sessionID: sessionID,
            payload: .text("done")
        )
        let secondUpdate = RemoteEvent(
            desktopInstanceID: "desktop-1",
            sequence: 3,
            type: .sessionUpdated,
            sessionID: sessionID,
            payload: .text("working2")
        )

        let result = RemoteEventCoalescer.coalesce([firstUpdate, runCompleted, secondUpdate])

        XCTAssertEqual(result, [runCompleted, secondUpdate])
        XCTAssertEqual(result.map(\.sequence), [2, 3])
    }

    func testEventCoalescerMaintainsMonotonicSequencesAcrossInterleavedDomains() {
        let sessionA = UUID()
        let sessionB = UUID()
        let events: [RemoteEvent] = [
            RemoteEvent(desktopInstanceID: "d", sequence: 1, type: .workspaceOpening, workspaceID: "ws-1"),
            RemoteEvent(desktopInstanceID: "d", sequence: 2, type: .catalogChanged),
            RemoteEvent(desktopInstanceID: "d", sequence: 3, type: .runProgressed, sessionID: sessionA, payload: .text("p1")),
            RemoteEvent(desktopInstanceID: "d", sequence: 4, type: .interactionCreated, sessionID: sessionA),
            RemoteEvent(desktopInstanceID: "d", sequence: 5, type: .workspaceReady, workspaceID: "ws-1"),
            RemoteEvent(desktopInstanceID: "d", sequence: 6, type: .sessionUpdated, sessionID: sessionB, payload: .text("b1")),
            RemoteEvent(desktopInstanceID: "d", sequence: 7, type: .runCompleted, sessionID: sessionA),
            RemoteEvent(desktopInstanceID: "d", sequence: 8, type: .sessionUpdated, sessionID: sessionA, payload: .text("a2")),
            RemoteEvent(desktopInstanceID: "d", sequence: 9, type: .catalogChanged),
            RemoteEvent(desktopInstanceID: "d", sequence: 10, type: .sessionUpdated, sessionID: sessionB, payload: .text("b2"))
        ]

        let result = RemoteEventCoalescer.coalesce(events)
        let sequences = result.map(\.sequence)

        XCTAssertEqual(sequences, [4, 5, 7, 8, 9, 10])
        XCTAssertEqual(sequences, sequences.sorted())
    }

    func testReplayBufferRemoveAllKeepsLatestCursorSyncedWithNextSequence() async {
        let buffer = RemoteEventReplayBuffer(capacity: 8)
        let desktopID = "desktop-1"

        _ = await buffer.append(RemoteEvent(desktopInstanceID: desktopID, type: .sessionCreated))
        _ = await buffer.append(RemoteEvent(desktopInstanceID: desktopID, type: .runStarted))
        _ = await buffer.append(RemoteEvent(desktopInstanceID: desktopID, type: .runCompleted))
        let cursorBeforeRemoveAll = await buffer.latestCursor()
        XCTAssertEqual(cursorBeforeRemoveAll, 3)

        await buffer.removeAll()

        let cursorAfterRemoveAll = await buffer.latestCursor()
        XCTAssertEqual(cursorAfterRemoveAll, 3)

        // A client already at the latest cursor is caught up, while any older cursor needs a snapshot.
        let caughtUp = await buffer.replay(after: 3, desktopInstanceID: desktopID)
        XCTAssertEqual(caughtUp, .events([]))
        let stale = await buffer.replay(after: 2, desktopInstanceID: desktopID)
        XCTAssertEqual(stale, .snapshotRequired)
        let zeroStale = await buffer.replay(after: 0, desktopInstanceID: desktopID)
        XCTAssertEqual(zeroStale, .snapshotRequired)

        // The next appended event continues monotonically right after latestCursor().
        let fourth = await buffer.append(RemoteEvent(desktopInstanceID: desktopID, type: .sessionUpdated))
        XCTAssertEqual(fourth.sequence, 4)
        let cursorAfterFourth = await buffer.latestCursor()
        XCTAssertEqual(cursorAfterFourth, 4)
        let replayFromThree = await buffer.replay(after: 3, desktopInstanceID: desktopID)
        XCTAssertEqual(replayFromThree, .events([fourth]))
        let replayFromTwo = await buffer.replay(after: 2, desktopInstanceID: desktopID)
        XCTAssertEqual(replayFromTwo, .snapshotRequired)
    }

    func testReplayBufferNilCursorFiltersByDesktopInstanceID() async {
        let buffer = RemoteEventReplayBuffer(capacity: 8)
        let desktop1Event = await buffer.append(RemoteEvent(desktopInstanceID: "desktop-1", type: .sessionCreated))
        _ = await buffer.append(RemoteEvent(desktopInstanceID: "desktop-2", type: .sessionCreated))
        let desktop1Second = await buffer.append(RemoteEvent(desktopInstanceID: "desktop-1", type: .runStarted))

        let replay = await buffer.replay(after: nil, desktopInstanceID: "desktop-1")
        XCTAssertEqual(replay, .events([desktop1Event, desktop1Second]))

        let subscriptionResult = await buffer.subscribe(after: nil, desktopInstanceID: "desktop-1")
        guard case let .subscription(subscription) = subscriptionResult else {
            return XCTFail("Expected subscription")
        }
        XCTAssertEqual(subscription.initialEvents, [desktop1Event, desktop1Second])
        await buffer.finishSubscriptions()
    }

    func testEventCoalescerScalesAcrossLargeFleetProjectionBatch() {
        let events = (0 ..< 2_000).flatMap { index in
            let sessionID = UUID()
            return [
                RemoteEvent(
                    desktopInstanceID: "desktop-1",
                    type: .runProgressed,
                    sessionID: sessionID,
                    payload: .text("stale-(index)")
                ),
                RemoteEvent(
                    desktopInstanceID: "desktop-1",
                    type: .sessionUpdated,
                    sessionID: sessionID,
                    payload: .text("latest-(index)")
                )
            ]
        }

        let result = RemoteEventCoalescer.coalesce(events)

        XCTAssertEqual(result.count, 2_000)
        XCTAssertTrue(result.allSatisfy { $0.type == .sessionUpdated })
    }

    func testSnapshotRoundTripsWithoutSecretAnswerData() throws {
        let session = RemoteSessionSummary(
            sessionID: UUID(),
            workspaceID: "workspace-1",
            runState: .waitingForInput,
            pendingInteraction: RemoteInteractionSummary(
                id: "interaction-1",
                kind: .secretInput,
                prompt: "Enter provider token",
                requiresSecureEntry: true
            ),
            isLive: true
        )
        let snapshot = RemoteSnapshot(
            desktop: RemoteDesktopSummary(
                instanceID: "desktop-1",
                displayName: "Mac",
                appVersion: "1.0",
                isAvailable: true
            ),
            connection: RemoteConnectionSummary(state: .connected),
            authorization: RemoteAuthorizationState(),
            sessions: [session],
            eventCursor: 12,
            transcriptRevisionEpoch: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
        )

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(RemoteSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("token-value"))
        XCTAssertTrue(decoded.sessions[0].pendingInteraction?.requiresSecureEntry == true)
    }

    func testCommandRoundTripDoesNotEchoSecretInResponse() throws {
        let request = RemoteCommandRequest(
            commandID: UUID(),
            operation: .respond,
            sessionID: UUID(),
            interactionID: UUID(),
            secret: "one-shot-secret"
        )
        let requestData = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(RemoteCommandRequest.self, from: requestData)
        XCTAssertEqual(decoded, request)

        let responseData = try JSONEncoder().encode(
            RemoteCommandResponse(
                commandID: request.commandID,
                accepted: true,
                sessionID: request.sessionID
            )
        )
        XCTAssertFalse(String(decoding: responseData, as: UTF8.self).contains("one-shot-secret"))
    }

    func testAttentionRemovalEventRoundTrips() throws {
        let attentionID = UUID()
        let event = RemoteEvent(
            desktopInstanceID: "desktop",
            sequence: 4,
            type: .interactionResolved,
            payload: .attentionRemoved(attentionID)
        )
        let decoded = try JSONDecoder().decode(RemoteEvent.self, from: JSONEncoder().encode(event))
        XCTAssertEqual(decoded, event)
    }

    func testCatalogChangedEventRoundTrips() throws {
        let event = RemoteEvent(
            desktopInstanceID: "desktop",
            sequence: 5,
            type: .catalogChanged,
            payload: .catalog(
                RemoteCatalogPayload(
                    workflows: [RemoteWorkflowDescriptor(id: "builtin-review", displayName: "Review", isBuiltIn: true)],
                    agents: [RemoteAgentDescriptor(id: "codexExec", displayName: "Codex CLI", models: ["default"], isAvailable: true)]
                )
            )
        )
        let decoded = try JSONDecoder().decode(RemoteEvent.self, from: JSONEncoder().encode(event))
        XCTAssertEqual(decoded, event)
    }

    func testTranscriptAndHistoryPagesRoundTrip() throws {
        let sessionID = UUID()
        let item = RemoteTranscriptItem(
            id: UUID(),
            turnID: UUID(),
            timestamp: Date(timeIntervalSince1970: 1),
            sequenceIndex: 1,
            kind: .activity,
            role: "assistant",
            text: "Done",
            toolName: "read_file",
            toolStatus: "success",
            detailAvailable: true,
            detailText: "Arguments: {}",
            detail: RemoteTranscriptDetail(
                argumentsJSON: "{}",
                reasoning: "Inspecting the selected file",
                keyPaths: ["Sources/App.swift"],
                exitCode: 0
            )
        )
        let transcript = RemoteTranscriptPage(sessionID: sessionID, items: [item], eventCursor: 5)
        let history = RemoteHistoryPage(entries: [
            RemoteHistoryEntry(
                id: sessionID,
                workspaceID: UUID().uuidString,
                sessionName: "Session",
                lastActivityAt: item.timestamp,
                turnCount: 1,
                runState: .completed
            )
        ])
        XCTAssertEqual(try JSONDecoder().decode(RemoteTranscriptPage.self, from: JSONEncoder().encode(transcript)), transcript)
        XCTAssertEqual(try JSONDecoder().decode(RemoteHistoryPage.self, from: JSONEncoder().encode(history)), history)
    }

    func testLegacyV1SnapshotFixtureDecodesWithParityMetadataAbsent() throws {
        let snapshot = try JSONDecoder().decode(
            RemoteSnapshot.self,
            from: fixtureData(named: "protocol-v1-snapshot")
        )

        XCTAssertEqual(snapshot.protocolVersion, 1)
        XCTAssertEqual(snapshot.eventCursor, 7)
        XCTAssertEqual(snapshot.sessions.count, 1)
        XCTAssertEqual(snapshot.sessions[0].workflow, "Review")
        XCTAssertNil(snapshot.sessions[0].workflowID)
        XCTAssertNil(snapshot.sessions[0].runStartedAt)
        XCTAssertNil(snapshot.sessions[0].transcriptRevision)
        XCTAssertNil(snapshot.transcriptRevisionEpoch)
        XCTAssertEqual(snapshot.workflowCatalog.count, 1)
        XCTAssertNil(snapshot.workflowCatalog[0].iconName)
        XCTAssertNil(snapshot.workflowCatalog[0].accentColorHex)
        XCTAssertNil(snapshot.workflowCatalog[0].descriptionText)
        XCTAssertNil(snapshot.workflowCatalog[0].featuredRank)
    }

    func testLegacyV1TranscriptFixtureDecodesAsLegacyForwardPage() throws {
        let page = try JSONDecoder().decode(
            RemoteTranscriptPage.self,
            from: fixtureData(named: "protocol-v1-transcript-page")
        )

        XCTAssertEqual(page.protocolVersion, 1)
        XCTAssertEqual(page.nextSequenceIndex, 5)
        XCTAssertTrue(page.hasMore)
        XCTAssertNil(page.pagingMode)
        XCTAssertNil(page.olderCursor)
        XCTAssertNil(page.hasOlder)
        XCTAssertNil(page.transcriptRevision)
        XCTAssertNil(page.transcriptRevisionEpoch)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertNil(page.items[0].semanticKind)
        XCTAssertNil(page.items[0].detailText)
        XCTAssertNil(page.items[0].detail)
    }

    func testParityMetadataRoundTripsAndRemainsDecodableByLegacyModels() throws {
        let sessionID = UUID()
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let workflow = RemoteWorkflowDescriptor(
            id: "builtin-review",
            displayName: "Review",
            isBuiltIn: true,
            requiredAuthority: .control,
            iconName: "checkmark.seal",
            accentColorHex: "#44AAFF",
            descriptionText: "Review the selected changes.",
            featuredRank: 1
        )
        let session = RemoteSessionSummary(
            sessionID: sessionID,
            workspaceID: "workspace-1",
            sessionName: "Parity",
            workflow: "Review",
            workflowID: workflow.id,
            runStartedAt: timestamp,
            transcriptRevision: 12,
            agent: "codexExec",
            runState: .working,
            childSessionIDs: [],
            lastUpdatedAt: timestamp,
            isLive: true
        )
        let item = RemoteTranscriptItem(
            id: UUID(),
            turnID: UUID(),
            timestamp: timestamp,
            sequenceIndex: 8,
            kind: .conclusion,
            semanticKind: .assistantAnswer,
            role: "assistant",
            text: "Done",
            summaryOnly: false,
            detailAvailable: false
        )
        let cursor = RemoteTranscriptCursor(
            sequenceIndex: item.sequenceIndex,
            timestamp: item.timestamp,
            itemID: item.id
        )
        let revisionEpoch = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
        let page = RemoteTranscriptPage(
            sessionID: sessionID,
            items: [item],
            eventCursor: 19,
            pagingMode: .recentBackward,
            olderCursor: cursor,
            hasOlder: true,
            transcriptRevision: 12,
            transcriptRevisionEpoch: revisionEpoch,
            chatConfiguration: RemoteChatConfiguration(
                selection: RemoteAgentSelection(agentID: "codexExec", modelID: "gpt-5.6-sol", reasoningEffort: "high")
            )
        )

        XCTAssertEqual(try roundTrip(workflow), workflow)
        XCTAssertEqual(try roundTrip(session), session)
        XCTAssertEqual(try roundTrip(item), item)
        XCTAssertEqual(try roundTrip(page), page)
        XCTAssertEqual(try roundTrip(page).transcriptRevisionEpoch, revisionEpoch)

        let legacyWorkflow = try JSONDecoder().decode(
            LegacyWorkflowDescriptor.self,
            from: JSONEncoder().encode(workflow)
        )
        XCTAssertEqual(legacyWorkflow.id, workflow.id)
        XCTAssertEqual(legacyWorkflow.displayName, workflow.displayName)
        XCTAssertEqual(legacyWorkflow.requiredAuthority, .control)

        let legacySession = try JSONDecoder().decode(
            LegacySessionSummary.self,
            from: JSONEncoder().encode(session)
        )
        XCTAssertEqual(legacySession.sessionID, sessionID)
        XCTAssertEqual(legacySession.workflow, "Review")
        XCTAssertEqual(legacySession.runState, .working)

        let legacyItem = try JSONDecoder().decode(
            LegacyTranscriptItem.self,
            from: JSONEncoder().encode(item)
        )
        XCTAssertEqual(legacyItem.kind, .conclusion)
        XCTAssertEqual(legacyItem.role, "assistant")

        let legacyPage = try JSONDecoder().decode(
            LegacyTranscriptPage.self,
            from: JSONEncoder().encode(page)
        )
        XCTAssertEqual(legacyPage.sessionID, sessionID)
        XCTAssertEqual(legacyPage.eventCursor, 19)
        XCTAssertFalse(legacyPage.hasMore)
    }

    func testAgentSelectionMetadataRoundTripsAndLegacySnapshotDefaultsRemainNil() throws {
        let effort = RemoteReasoningEffortDescriptor(id: "high", displayName: "High")
        let model = RemoteModelDescriptor(
            id: "gpt-5.6-sol",
            displayName: "GPT-5.6 Sol",
            reasoningEfforts: [effort],
            defaultReasoningEffortID: effort.id
        )
        let agent = RemoteAgentDescriptor(
            id: "codexExec",
            displayName: "Codex CLI",
            models: ["gpt-5.6-sol-high"],
            isAvailable: true,
            modelDescriptors: [model],
            defaultModelID: model.id
        )
        let controls = RemoteSessionConfigurationControls(
            agent: RemoteSelectionControl(isMutable: false, allowedValueIDs: [agent.id]),
            model: RemoteSelectionControl(isMutable: true, allowedValueIDs: [model.id]),
            reasoningEffort: RemoteSelectionControl(isMutable: true, allowedValueIDs: [effort.id])
        )
        let session = RemoteSessionSummary(
            sessionID: UUID(),
            workspaceID: "workspace",
            agent: agent.id,
            model: model.id,
            reasoningEffort: effort.id,
            configurationControls: controls,
            runState: .idle,
            isLive: true
        )
        let metadata = RemoteCatalogMetadata(
            defaultAgentID: agent.id,
            defaultSelection: RemoteAgentSelection(
                agentID: agent.id,
                modelID: model.id,
                reasoningEffort: effort.id
            ),
            supportsStartSelection: true,
            supportsSessionConfiguration: true
        )
        let snapshot = RemoteSnapshot(
            desktop: RemoteDesktopSummary(instanceID: "desktop", displayName: "Mac", appVersion: "test", isAvailable: true),
            connection: RemoteConnectionSummary(state: .connected),
            authorization: RemoteAuthorizationState(),
            sessions: [session],
            agentCatalog: [agent],
            agentCatalogMetadata: metadata
        )
        let response = RemoteCommandResponse(
            commandID: UUID(),
            accepted: true,
            sessionID: session.sessionID,
            resolvedSelection: RemoteAgentSelection(
                agentID: agent.id,
                modelID: model.id,
                reasoningEffort: effort.id
            )
        )

        XCTAssertEqual(try roundTrip(snapshot), snapshot)
        XCTAssertEqual(try roundTrip(response), response)

        let legacySnapshot = try JSONDecoder().decode(
            RemoteSnapshot.self,
            from: fixtureData(named: "protocol-v1-snapshot")
        )
        XCTAssertNil(legacySnapshot.agentCatalogMetadata)
        XCTAssertNil(legacySnapshot.sessions.first?.configurationControls)
    }

    func testTranscriptCursorRoundTripsAndUsesDeterministicTotalOrder() throws {
        let earlyID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let lateID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let timestamp = Date(timeIntervalSince1970: 100)
        let cursors = [
            RemoteTranscriptCursor(sequenceIndex: 2, timestamp: timestamp, itemID: earlyID),
            RemoteTranscriptCursor(sequenceIndex: 1, timestamp: timestamp.addingTimeInterval(1), itemID: lateID),
            RemoteTranscriptCursor(sequenceIndex: 1, timestamp: timestamp, itemID: lateID),
            RemoteTranscriptCursor(sequenceIndex: 1, timestamp: timestamp, itemID: earlyID)
        ]

        XCTAssertEqual(cursors.sorted(), [cursors[3], cursors[2], cursors[1], cursors[0]])
        XCTAssertEqual(try roundTrip(cursors[0]), cursors[0])
    }

    func testTranscriptRevisionEventRoundTripsAsNumericTextOnly() throws {
        let event = RemoteEvent(
            desktopInstanceID: "desktop-1",
            sequence: 9,
            type: .transcriptItemsAppended,
            workspaceID: "workspace-1",
            sessionID: UUID(),
            payload: .text("42")
        )
        let data = try JSONEncoder().encode(event)
        let encoded = String(decoding: data, as: UTF8.self)

        XCTAssertEqual(try JSONDecoder().decode(RemoteEvent.self, from: data), event)
        XCTAssertTrue(encoded.contains("transcript_items_appended"))
        XCTAssertTrue(encoded.contains("\"text\":\"42\""))
        XCTAssertFalse(encoded.contains("argumentsJSON"))
        XCTAssertFalse(encoded.contains("resultJSON"))
        XCTAssertFalse(encoded.contains("reasoning"))
    }

    func testSecretsAndRawDetailsDoNotLeakIntoOrdinaryProtocolProjections() throws {
        let secret = "ONE_SHOT_SECRET_MARKER"
        let rawDetail = "RAW_TOOL_DETAIL_MARKER"
        let sessionID = UUID()
        let request = RemoteCommandRequest(
            operation: .respond,
            sessionID: sessionID,
            interactionID: UUID(),
            secret: secret
        )
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(request), as: UTF8.self).contains(secret))

        let session = RemoteSessionSummary(
            sessionID: sessionID,
            workspaceID: "workspace-1",
            runState: .waitingForInput,
            pendingInteraction: RemoteInteractionSummary(
                id: "interaction-1",
                kind: .secretInput,
                prompt: "Enter a credential",
                requiresSecureEntry: true
            ),
            isLive: true
        )
        let snapshot = RemoteSnapshot(
            desktop: RemoteDesktopSummary(
                instanceID: "desktop-1",
                displayName: "Mac",
                appVersion: "1.0",
                isAvailable: true
            ),
            connection: RemoteConnectionSummary(state: .connected),
            authorization: RemoteAuthorizationState(),
            sessions: [session]
        )
        let defaultPage = RemoteTranscriptPage(
            sessionID: sessionID,
            items: [RemoteTranscriptItem(
                id: UUID(),
                turnID: UUID(),
                timestamp: Date(timeIntervalSince1970: 1),
                sequenceIndex: 1,
                kind: .activity,
                semanticKind: .compactActivity,
                role: "tool",
                toolName: "exec",
                detailAvailable: true
            )],
            pagingMode: .recentBackward,
            hasOlder: false,
            transcriptRevision: 1
        )
        let revisionEvent = RemoteEvent(
            desktopInstanceID: "desktop-1",
            type: .transcriptItemsAppended,
            sessionID: sessionID,
            payload: .text("1")
        )
        let response = RemoteCommandResponse(
            commandID: request.commandID,
            accepted: true,
            sessionID: sessionID
        )

        for value in [
            try JSONEncoder().encode(snapshot),
            try JSONEncoder().encode(defaultPage),
            try JSONEncoder().encode(revisionEvent),
            try JSONEncoder().encode(response)
        ] {
            let encoded = String(decoding: value, as: UTF8.self)
            XCTAssertFalse(encoded.contains(secret))
            XCTAssertFalse(encoded.contains(rawDetail))
            XCTAssertFalse(encoded.contains("argumentsJSON"))
            XCTAssertFalse(encoded.contains("resultJSON"))
            XCTAssertFalse(encoded.contains("reasoning"))
        }

        let optInDetail = RemoteTranscriptDetail(argumentsJSON: rawDetail)
        XCTAssertTrue(
            String(decoding: try JSONEncoder().encode(optInDetail), as: UTF8.self).contains(rawDetail)
        )
    }

    func testNotificationEnvelopeIsEncryptedAndRoundTrips() throws {
        let payload = RemoteNotificationPayload(
            category: .approvalRequired,
            desktopInstanceID: "desktop-1",
            sessionID: UUID(),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            title: "RepoPrompt needs approval",
            body: "Open RepoPrompt Remote to continue."
        )
        let envelope = try RemoteNotificationCrypto.seal(
            payload,
            credential: "device-credential",
            desktopInstanceID: "desktop-1",
            deviceID: "device-1"
        )
        XCTAssertEqual(envelope.version, 2)
        let encoded = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
        XCTAssertFalse(encoded.contains(payload.title))
        XCTAssertFalse(encoded.contains(payload.body))
        XCTAssertEqual(
            try RemoteNotificationCrypto.open(
                envelope,
                credential: "device-credential",
                expectedDesktopInstanceID: "desktop-1",
                expectedDeviceID: "device-1"
            ),
            payload
        )
        XCTAssertThrowsError(
            try RemoteNotificationCrypto.open(envelope, credential: "wrong", expectedDesktopInstanceID: "desktop-1")
        )
        XCTAssertThrowsError(
            try RemoteNotificationCrypto.open(
                envelope,
                credential: "device-credential",
                expectedDesktopInstanceID: "desktop-1",
                expectedDeviceID: "other-device"
            )
        )
        for badVersion in [0, 3] {
            let unsupportedVersion = RemoteNotificationEnvelope(
                version: badVersion,
                envelopeID: envelope.envelopeID,
                desktopInstanceID: envelope.desktopInstanceID,
                deviceID: envelope.deviceID,
                category: envelope.category,
                sessionID: envelope.sessionID,
                createdAt: envelope.createdAt,
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            )
            XCTAssertThrowsError(
                try RemoteNotificationCrypto.open(
                    unsupportedVersion,
                    credential: "device-credential",
                    expectedDesktopInstanceID: "desktop-1",
                    expectedDeviceID: "device-1"
                )
            ) { error in
                XCTAssertEqual(error as? RemoteNotificationCryptoError, .unsupportedVersion)
            }
        }
    }

    func testNotificationCryptoBindsEnvelopeMetadataWithAADAndRejectsTampering() throws {
        let sessionID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = RemoteNotificationPayload(
            category: .approvalRequired,
            desktopInstanceID: "desktop-1",
            sessionID: sessionID,
            createdAt: createdAt,
            title: "Approval needed",
            body: "Review pending command."
        )
        let envelope = try RemoteNotificationCrypto.seal(
            payload,
            credential: "device-credential",
            desktopInstanceID: "desktop-1",
            deviceID: "device-1"
        )
        XCTAssertEqual(envelope.version, 2)

        // Unmodified envelope opens after JSON round-trip.
        let roundTripped = try JSONDecoder().decode(
            RemoteNotificationEnvelope.self,
            from: JSONEncoder().encode(envelope)
        )
        XCTAssertEqual(
            try RemoteNotificationCrypto.open(roundTripped, credential: "device-credential"),
            payload
        )

        // Tampering any AAD-bound metadata field (including downgrading version to 1) must fail decryption.
        let tamperedEnvelopes: [RemoteNotificationEnvelope] = [
            // Tampered version (downgrade 2 -> 1)
            RemoteNotificationEnvelope(
                version: 1,
                envelopeID: envelope.envelopeID,
                desktopInstanceID: envelope.desktopInstanceID,
                deviceID: envelope.deviceID,
                category: envelope.category,
                sessionID: envelope.sessionID,
                createdAt: envelope.createdAt,
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            ),
            // Tampered envelopeID
            RemoteNotificationEnvelope(
                version: envelope.version,
                envelopeID: UUID(),
                desktopInstanceID: envelope.desktopInstanceID,
                deviceID: envelope.deviceID,
                category: envelope.category,
                sessionID: envelope.sessionID,
                createdAt: envelope.createdAt,
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            ),
            // Tampered deviceID
            RemoteNotificationEnvelope(
                version: envelope.version,
                envelopeID: envelope.envelopeID,
                desktopInstanceID: envelope.desktopInstanceID,
                deviceID: "device-tampered",
                category: envelope.category,
                sessionID: envelope.sessionID,
                createdAt: envelope.createdAt,
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            ),
            // Tampered desktopInstanceID
            RemoteNotificationEnvelope(
                version: envelope.version,
                envelopeID: envelope.envelopeID,
                desktopInstanceID: "desktop-tampered",
                deviceID: envelope.deviceID,
                category: envelope.category,
                sessionID: envelope.sessionID,
                createdAt: envelope.createdAt,
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            ),
            // Tampered createdAt
            RemoteNotificationEnvelope(
                version: envelope.version,
                envelopeID: envelope.envelopeID,
                desktopInstanceID: envelope.desktopInstanceID,
                deviceID: envelope.deviceID,
                category: envelope.category,
                sessionID: envelope.sessionID,
                createdAt: createdAt.addingTimeInterval(60),
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            ),
            // Tampered category
            RemoteNotificationEnvelope(
                version: envelope.version,
                envelopeID: envelope.envelopeID,
                desktopInstanceID: envelope.desktopInstanceID,
                deviceID: envelope.deviceID,
                category: .completed,
                sessionID: envelope.sessionID,
                createdAt: envelope.createdAt,
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            ),
            // Tampered sessionID
            RemoteNotificationEnvelope(
                version: envelope.version,
                envelopeID: envelope.envelopeID,
                desktopInstanceID: envelope.desktopInstanceID,
                deviceID: envelope.deviceID,
                category: envelope.category,
                sessionID: UUID(),
                createdAt: envelope.createdAt,
                nonce: envelope.nonce,
                ciphertext: envelope.ciphertext,
                authenticationTag: envelope.authenticationTag
            )
        ]

        for tampered in tamperedEnvelopes {
            XCTAssertThrowsError(
                try RemoteNotificationCrypto.open(tampered, credential: "device-credential")
            ) { error in
                XCTAssertEqual(error as? RemoteNotificationCryptoError, .invalidPayload)
            }
        }
    }

    func testNotificationCryptoOpensLegacyV1EnvelopeWithoutAAD() throws {
        let credential = "device-credential"
        let sessionID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = RemoteNotificationPayload(
            category: .agentNeedsInput,
            desktopInstanceID: "desktop-legacy",
            sessionID: sessionID,
            createdAt: createdAt,
            title: "Legacy Mac alert",
            body: "Sent by a paired Mac running v1."
        )

        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(credential.utf8)),
            salt: Data("RepoPromptRemoteNotification-v1".utf8),
            info: Data("paired-device-notification".utf8),
            outputByteCount: 32
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(payload)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        let combined = try XCTUnwrap(sealed.combined)
        let nonceLength = sealed.nonce.withUnsafeBytes { $0.count }
        let nonce = combined.prefix(nonceLength)
        let ciphertext = combined.dropFirst(nonceLength).dropLast(sealed.tag.count)

        let legacyEnvelope = RemoteNotificationEnvelope(
            version: 1,
            envelopeID: UUID(),
            desktopInstanceID: "desktop-legacy",
            deviceID: "device-1",
            category: payload.category,
            sessionID: payload.sessionID,
            createdAt: payload.createdAt,
            nonce: nonce.base64EncodedString(),
            ciphertext: Data(ciphertext).base64EncodedString(),
            authenticationTag: sealed.tag.base64EncodedString()
        )

        XCTAssertEqual(
            try RemoteNotificationCrypto.open(
                legacyEnvelope,
                credential: credential,
                expectedDesktopInstanceID: "desktop-legacy",
                expectedDeviceID: "device-1"
            ),
            payload
        )

        // Claiming a legacy v1 ciphertext is v2 must fail AAD verification.
        let spoofedV2 = RemoteNotificationEnvelope(
            version: 2,
            envelopeID: legacyEnvelope.envelopeID,
            desktopInstanceID: legacyEnvelope.desktopInstanceID,
            deviceID: legacyEnvelope.deviceID,
            category: legacyEnvelope.category,
            sessionID: legacyEnvelope.sessionID,
            createdAt: legacyEnvelope.createdAt,
            nonce: legacyEnvelope.nonce,
            ciphertext: legacyEnvelope.ciphertext,
            authenticationTag: legacyEnvelope.authenticationTag
        )
        XCTAssertThrowsError(
            try RemoteNotificationCrypto.open(spoofedV2, credential: credential)
        ) { error in
            XCTAssertEqual(error as? RemoteNotificationCryptoError, .invalidPayload)
        }
    }

    func testDiagnosticsAndNotificationRegistrationRoundTrip() throws {
        let registration = RemoteNotificationRegistration(
            platform: .apns,
            deviceToken: "token",
            relayURL: "https://relay.example/v1/notify"
        )
        let request = RemoteCommandRequest(
            operation: .registerNotifications,
            notificationRegistration: registration
        )
        XCTAssertEqual(
            try JSONDecoder().decode(RemoteCommandRequest.self, from: JSONEncoder().encode(request)),
            request
        )

        let diagnostics = RemoteDiagnostics(
            gatewayState: "running",
            lastEventCursor: 9,
            pairedDevice: true,
            notificationRegistration: true,
            notificationRelayConfigured: true
        )
        XCTAssertEqual(
            try JSONDecoder().decode(RemoteDiagnostics.self, from: JSONEncoder().encode(diagnostics)),
            diagnostics
        )
    }

    private func fixtureData(named name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
    }

    func testContextBuilderCommandAndResultRoundTrip() throws {
        let request = RemoteCommandRequest(
            operation: .contextBuilder,
            workspaceID: "workspace-1",
            message: "Make a plan for the next release",
            contextBuilderResponseType: "plan"
        )
        let response = RemoteCommandResponse(
            commandID: request.commandID,
            accepted: true,
            workspaceID: request.workspaceID,
            message: "Context Builder completed.",
            contextBuilderResult: RemoteContextBuilderResult(
                tabID: "tab-1",
                status: "completed",
                prompt: "A rewritten task",
                fileCount: 12,
                totalTokens: 900,
                responseType: "plan",
                plan: "1. Implement\n2. Verify"
            )
        )

        XCTAssertEqual(try JSONDecoder().decode(RemoteCommandRequest.self, from: JSONEncoder().encode(request)), request)
        XCTAssertEqual(try JSONDecoder().decode(RemoteCommandResponse.self, from: JSONEncoder().encode(response)), response)
    }
}

/// Frozen protocol-v1 decoder shapes prove additive fields are ignored by old clients.
private struct LegacyWorkflowDescriptor: Decodable {
    let id: String
    let displayName: String
    let isBuiltIn: Bool
    let requiredAuthority: RemoteAuthorityLevel
}

private struct LegacySessionSummary: Decodable {
    let sessionID: UUID
    let workspaceID: String
    let workflow: String?
    let runState: RemoteRunState
    let childSessionIDs: [UUID]
    let lastUpdatedAt: Date
    let isLive: Bool
}

private struct LegacyTranscriptItem: Decodable {
    let id: UUID
    let turnID: UUID
    let timestamp: Date
    let sequenceIndex: Int
    let kind: RemoteTranscriptItemKind
    let role: String
    let summaryOnly: Bool
    let detailAvailable: Bool
}

private struct LegacyTranscriptPage: Decodable {
    let protocolVersion: Int
    let sessionID: UUID
    let items: [LegacyTranscriptItem]
    let nextSequenceIndex: Int?
    let hasMore: Bool
    let eventCursor: UInt64
}

import RepoPromptRemoteProtocol
@testable import RepoPromptRemote
import XCTest

@MainActor
final class RemoteComposerDraftTests: XCTestCase {
    private func file(_ name: String = "file.txt") -> RemoteDraftAttachment {
        RemoteDraftAttachment(name: name, bytes: Data([1, 2, 3]), thumbnail: nil)
    }

    func testDraftSurvivesNavigationWithoutCrossingWorkspacesSessionsOrPairings() async {
        let store = RemoteComposerDraftStore()
        let sessionID = UUID()
        let session = store.draft(workspaceID: "A", sessionID: sessionID)
        session.message = "Unsent"
        await session.load([file()], read: { $0 }, onError: { XCTFail($0) })
        let launch = store.draft(workspaceID: "A")
        launch.workflowID = "review"
        launch.selection = RemoteAgentSelection(agentID: "codex", modelID: "model", reasoningEffort: "high")
        launch.interviewFirst = true

        XCTAssertFalse(store.draft(workspaceID: "B", sessionID: sessionID).hasContent)
        XCTAssertFalse(store.draft(workspaceID: "B").hasContent)
        XCTAssertFalse(store.draft(workspaceID: "A", sessionID: UUID()).hasContent)
        XCTAssertFalse(RemoteComposerDraftStore().draft(workspaceID: "A", sessionID: sessionID).hasContent)
        XCTAssertEqual(store.draft(workspaceID: "A", sessionID: sessionID).message, "Unsent")
        XCTAssertEqual(store.draft(workspaceID: "A", sessionID: sessionID).files.map(\.name), ["file.txt"])
        XCTAssertEqual(store.draft(workspaceID: "A").selection?.reasoningEffort, "high")
        XCTAssertTrue(store.draft(workspaceID: "A").interviewFirst)
        XCTAssertEqual(store.indicators, [launch.key: .draft, session.key: .draft])
        launch.discard()
        XCTAssertFalse(launch.hasContent)
        XCTAssertEqual(store.indicators, [session.key: .draft])
    }

    func testOnlyMatchingAcceptanceClearsSubmittedContentAndPreservesNewTyping() async {
        let store = RemoteComposerDraftStore()
        let draft = store.draft(workspaceID: "A", sessionID: UUID())
        let other = store.draft(workspaceID: "A")
        other.message = "Other"
        draft.message = "Original"
        await draft.load([file()], read: { $0 }, onError: { XCTFail($0) })
        let id = UUID()
        draft.beginSend(id)
        draft.discard()
        XCTAssertEqual(draft.message, "Original")
        XCTAssertEqual(store.indicators[draft.key], .sending)
        store.record(.init(commandID: UUID(), operation: .followUp, outcome: .accepted))
        XCTAssertEqual(draft.pendingSendID, id)
        draft.message = "New text"
        store.record(.init(commandID: id, operation: .followUp, outcome: .accepted))

        XCTAssertNil(draft.pendingSendID)
        XCTAssertEqual(draft.message, "New text")
        XCTAssertTrue(draft.files.isEmpty)
        XCTAssertEqual(other.message, "Other")
        XCTAssertEqual(store.indicators[draft.key], .draft)
        let nextID = UUID()
        draft.beginSend(nextID)
        store.record(.init(commandID: nextID, operation: .followUp, outcome: .accepted))
        XCTAssertNil(store.indicators[draft.key])
        XCTAssertFalse(draft.hasContent)
    }

    func testRejectedAndFailedSendsKeepFilesOptionsAndTextForManualRetry() async {
        let store = RemoteComposerDraftStore()
        let draft = store.draft(workspaceID: "A")
        draft.message = "Please review"
        draft.workflowID = "review"
        draft.interviewFirst = true
        await draft.load([file()], read: { $0 }, onError: { XCTFail($0) })
        for outcome in [RemoteCommandCompletion.Outcome.rejected, .failed] {
            let id = UUID()
            draft.beginSend(id)
            store.record(.init(commandID: id, operation: .startRun, outcome: outcome))
            XCTAssertNil(draft.pendingSendID)
            XCTAssertEqual(draft.message, "Please review")
            XCTAssertEqual(draft.workflowID, "review")
            XCTAssertTrue(draft.interviewFirst)
            XCTAssertEqual(draft.files.count, 1)
            XCTAssertEqual(store.indicators[draft.key], .draft)
        }
        let id = UUID()
        draft.beginSend(id)
        store.record(.init(commandID: id, operation: .startRun, outcome: .accepted))
        XCTAssertFalse(draft.hasContent)
    }

    func testDiscardDuringImportIgnoresLateReadAndAllowsAnotherImport() async {
        let store = RemoteComposerDraftStore()
        let draft = store.draft(workspaceID: "A")
        await draft.load([file("late")], read: { attachment in
            draft.discard()
            await draft.load([self.file("new")], read: { $0 }, onError: { XCTFail($0) })
            return attachment
        }, onError: { XCTFail($0) })
        XCTAssertFalse(draft.isLoading)
        XCTAssertEqual(draft.files.map(\.name), ["new"])
    }

    func testUnpairDropsEvenRetainedReferencesAndAnInProgressImport() async {
        let store = RemoteComposerDraftStore()
        let draft = store.draft(workspaceID: "A")
        draft.message = "Unsent"
        draft.pendingConfigurationID = UUID()
        await draft.load([file()], read: { attachment in
            store.removeAll()
            return attachment
        }, onError: { XCTFail($0) })
        XCTAssertTrue(store.indicators.isEmpty)
        XCTAssertNil(draft.pendingConfigurationID)
        XCTAssertFalse(draft.hasContent)
        XCTAssertFalse(draft.isLoading)
        draft.message = "Late edit"
        XCTAssertFalse(store.draft(workspaceID: "A").hasContent)
        XCTAssertTrue(store.indicators.isEmpty)
    }

    func testAttachmentBudgetAcrossChatsNeverEvictsExistingFiles() async {
        let store = RemoteComposerDraftStore(attachmentBudget: 4)
        let first = store.draft(workspaceID: "A")
        let second = store.draft(workspaceID: "B")
        var errors: [String] = []
        await first.load([file()], read: { $0 }, onError: { XCTFail($0) })
        await second.load([file()], read: { $0 }, onError: { errors.append($0) })
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(second.files.isEmpty)
        XCTAssertEqual(first.files.count, 1)
        first.discard()
        await second.load([file()], read: { $0 }, onError: { XCTFail($0) })
        XCTAssertEqual(second.files.count, 1)
    }
}

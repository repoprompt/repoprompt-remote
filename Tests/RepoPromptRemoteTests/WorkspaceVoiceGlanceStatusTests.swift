import RepoPromptRemoteProtocol
import XCTest
@testable import RepoPromptRemote

final class WorkspaceVoiceGlanceStatusTests: XCTestCase {
    func testStartingAndReconnectingNeverLookConnectedEvenWhenUnmuted() {
        XCTAssertEqual(WorkspaceVoiceGlanceStatus(mediaReady: false, hasConnected: false, isMuted: false), .connecting)
        XCTAssertEqual(WorkspaceVoiceGlanceStatus(mediaReady: false, hasConnected: true, isMuted: false), .reconnecting)
        XCTAssertEqual(WorkspaceVoiceGlanceStatus(mediaReady: false, hasConnected: true, isMuted: true), .reconnecting)
    }

    func testConfirmedMediaShowsMuteAndStaleContentIsUnavailable() {
        XCTAssertEqual(WorkspaceVoiceGlanceStatus(mediaReady: true, hasConnected: true, isMuted: false), .connected)
        XCTAssertEqual(WorkspaceVoiceGlanceStatus(mediaReady: true, hasConnected: true, isMuted: true), .muted)
        for status: WorkspaceVoiceGlanceStatus in [.connecting, .connected, .muted, .reconnecting] {
            XCTAssertEqual(status.displayed(isStale: true), .unavailable)
            XCTAssertEqual(status.displayed(isStale: false), status)
        }
    }

    func testMuteAndUnmuteCanBothPublishBeforeTheNextGatewayPoll() {
        var updates = WorkspaceVoiceGlanceUpdates()
        let now = Date(timeIntervalSince1970: 100)
        XCTAssertNotNil(updates.staleDateForUpdate(.connected, now: now))
        XCTAssertNotNil(updates.staleDateForUpdate(.muted, now: now + 0.1))
        XCTAssertNotNil(updates.staleDateForUpdate(.connected, now: now + 0.2))
        XCTAssertNil(updates.staleDateForUpdate(.connected, now: now + 0.3))
    }

    func testStatusChangesAreImmediateButIdenticalPollsAreCoalesced() {
        var updates = WorkspaceVoiceGlanceUpdates()
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(updates.staleDateForUpdate(.connecting, now: start), start + 25)
        XCTAssertNil(updates.staleDateForUpdate(.connecting, now: start + 0.6))
        XCTAssertEqual(updates.staleDateForUpdate(.connected, now: start + 2), start + 27)
        XCTAssertNil(updates.staleDateForUpdate(.connected, now: start + 11))
        XCTAssertEqual(updates.staleDateForUpdate(.connected, now: start + 12), start + 37)
        XCTAssertEqual(updates.staleDateForUpdate(.reconnecting, now: start + 13), start + 38)
    }
}

final class WorkspaceVoiceStartModeTests: XCTestCase {
    func testRecoverySupportAloneAlwaysStartsANewCall() {
        let id = UUID()
        XCTAssertEqual(WorkspaceVoiceStartMode(
            workspaceID: id, supportsRecovery: true, recoveryWorkspaceID: id, recovery: nil
        ), .newCall(canSave: true))
    }

    func testOnlyMatchingSavedConversationOffersResume() {
        let id = UUID()
        let saved = RemoteWorkspaceVoiceRecovery(id: UUID(), updatedAt: Date())
        XCTAssertEqual(WorkspaceVoiceStartMode(
            workspaceID: id, supportsRecovery: true, recoveryWorkspaceID: id, recovery: saved
        ), .interrupted(saved))
        XCTAssertEqual(WorkspaceVoiceStartMode(
            workspaceID: UUID(), supportsRecovery: true, recoveryWorkspaceID: id, recovery: saved
        ), .newCall(canSave: true))
        XCTAssertEqual(WorkspaceVoiceStartMode(
            workspaceID: id, supportsRecovery: false, recoveryWorkspaceID: id, recovery: saved
        ), .newCall(canSave: false))
    }
}

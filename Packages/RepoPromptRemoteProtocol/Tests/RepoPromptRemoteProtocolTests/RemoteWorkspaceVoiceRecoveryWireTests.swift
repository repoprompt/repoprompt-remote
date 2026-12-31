import Foundation
@testable import RepoPromptRemoteProtocol
import XCTest

final class RemoteWorkspaceVoiceRecoveryWireTests: XCTestCase {
    func testOlderStartDecodesWithoutCheckpointingOrResume() throws {
        let scope = UUID()
        let id = UUID()
        let legacy = try JSONSerialization.data(withJSONObject: [
            "action": "start", "callID": id.uuidString, "workspaceID": scope.uuidString, "offerSDP": "v=0"
        ])
        let request = try JSONDecoder().decode(RemoteWorkspaceVoiceRequest.self, from: legacy)
        XCTAssertTrue(request.isValid)
        XCTAssertNil(request.clientInstanceID)
        XCTAssertNil(request.saveForRecovery)
    }

    func testResumeNeedsNewPeerAndMatchingRecoveryReference() throws {
        let workspace = UUID()
        let newCall = UUID()
        let oldCall = UUID()
        let client = UUID()
        XCTAssertFalse(RemoteWorkspaceVoiceRequest(action: .resume, callID: newCall, workspaceID: workspace,
                                                   offerSDP: "v=0", clientInstanceID: client).isValid)
        XCTAssertFalse(RemoteWorkspaceVoiceRequest(action: .resume, callID: oldCall, workspaceID: workspace,
                                                   offerSDP: "v=0", clientInstanceID: client, recoveryID: oldCall).isValid)
        let request = RemoteWorkspaceVoiceRequest(action: .resume, callID: newCall, workspaceID: workspace,
                                                  offerSDP: "v=0", clientInstanceID: client, recoveryID: oldCall)
        XCTAssertTrue(request.isValid)
        XCTAssertTrue(request.opensAudio)
        XCTAssertTrue(request.requiresVoiceConsent)
        XCTAssertEqual(try JSONDecoder().decode(RemoteWorkspaceVoiceRequest.self, from: JSONEncoder().encode(request)), request)
    }

    func testRecoveryProbeDoesNotOpenAudio() {
        let request = RemoteWorkspaceVoiceRequest(action: .recovery, callID: UUID(), workspaceID: UUID(), clientInstanceID: UUID())
        XCTAssertTrue(request.isValid)
        XCTAssertFalse(request.opensAudio)
        XCTAssertTrue(request.requiresVoiceConsent)
    }
}

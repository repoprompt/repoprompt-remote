import Foundation
import XCTest
@testable import RepoPromptRemote

final class WorkspaceVoiceLaunchLinkTests: XCTestCase {
    func testWidgetURLUsesTheAppsSelectedWorkspaceRoute() throws {
        let url = try XCTUnwrap(URL(string: "rpremote://voice"))
        XCTAssertEqual(WorkspaceVoiceLaunchLink.url, url)
        XCTAssertTrue(WorkspaceVoiceLaunchLink.matches(WorkspaceVoiceLaunchLink.url))
    }

    func testMatchesSchemeAndHostCaseInsensitively() throws {
        for raw in ["RPREMOTE://VOICE", "RpRemote://Voice", "rpremote://VOICE", "RPREMOTE://voice"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(WorkspaceVoiceLaunchLink.matches(url), raw)
        }
    }

    func testVoiceDoesNotClaimOtherLinksOrWorkspaceOverrides() throws {
        let invalid = [
            "rpremote://pair",
            "rpremote://voice/path",
            "rpremote://voice?workspace=\(UUID())",
            "rpremote://voice#fragment",
            "rpremote://guest@voice",
            "rpremote://voice:25",
            "https://voice"
        ]
        for value in invalid {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertFalse(WorkspaceVoiceLaunchLink.matches(url), value)
        }
    }
}

extension WorkspaceVoiceLaunchLinkTests {
    @MainActor
    func testIntentionalEndSurvivesPhoneReopenAndStaysScopedToPairing() async throws {
        let suite = "voice-end-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = RemoteWorkspaceVoicePendingEnds(defaults: defaults)
        let end = RemoteWorkspaceVoicePendingEnds.Entry(
            deviceID: "paired-owner", callID: UUID(), workspaceID: UUID(), createdAt: Date()
        )
        old.add(end)
        let restarted = RemoteWorkspaceVoicePendingEnds(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(restarted.forDevice("paired-owner"), [end])
        XCTAssertTrue(restarted.forDevice("replacement-pairing").isEmpty)
        restarted.remove(end)
        XCTAssertTrue(old.forDevice("paired-owner").isEmpty)
    }
}

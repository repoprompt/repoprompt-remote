import CarPlay
import XCTest
@testable import RepoPromptRemote

final class CarPlayVoiceTests: XCTestCase {
    func testBundledSceneResolvesToTheNativeDelegate() throws {
        guard #available(iOS 26.4, *) else { throw XCTSkip("CarPlay voice requires iOS 26.4") }
        let manifest = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") as? [String: Any])
        let configurations = try XCTUnwrap(manifest["UISceneConfigurations"] as? [String: Any])
        let scenes = try XCTUnwrap(configurations["CPTemplateApplicationSceneSessionRoleApplication"] as? [[String: String]])
        XCTAssertEqual(scenes.count, 1)
        XCTAssertEqual(scenes.first?["UISceneClassName"], "CPTemplateApplicationScene")
        let delegate = try XCTUnwrap(scenes.first?["UISceneDelegateClassName"])
        XCTAssertTrue(NSClassFromString(delegate) === CarPlaySceneDelegate.self)
    }

    #if compiler(>=6.3)
    @MainActor
    func testNativeTemplateAlwaysProvidesEndAndOffersResumeOnlyInStandby() throws {
        guard #available(iOS 26.4, *) else { throw XCTSkip("Requires CarPlay voice controls") }
        let scene = CarPlaySceneDelegate()
        let template = scene.makeTemplate(for: CarPlayVoiceRequest(workspaceID: UUID()))
        XCTAssertEqual(template.voiceControlStates.count, CarPlayVoiceStatus.allCases.count)
        for state in template.voiceControlStates {
            let status = try XCTUnwrap(CarPlayVoiceStatus(rawValue: state.identifier))
            let actions = state.actionButtons.compactMap(\.title)
            switch status {
            case .connecting: XCTAssertEqual(actions, ["End"])
            case .standby: XCTAssertEqual(actions, ["Resume", "End"])
            default: XCTAssertEqual(actions, ["Pause", "End"])
            }
        }
    }
    #endif

    func testTapRequiresVisibleTemplateAndSameEligibleWorkspace() {
        let id = UUID()
        let savedID = UUID()
        XCTAssertNil(CarPlayVoiceRequest(workspaceID: id).resumeID)
        var pending = CarPlayVoiceRequest(workspaceID: id, resumeID: savedID)
        XCTAssertEqual(pending.resumeID, savedID)
        XCTAssertNotEqual(pending.callID, savedID)
        XCTAssertFalse(pending.begin(visible: false, eligibleWorkspace: id))
        XCTAssertFalse(pending.begin(visible: true, eligibleWorkspace: nil))
        XCTAssertFalse(pending.begin(visible: true, eligibleWorkspace: UUID()))
        XCTAssertFalse(pending.owns(pending.callID))
        XCTAssertTrue(pending.begin(visible: true, eligibleWorkspace: id))
        XCTAssertFalse(pending.begin(visible: true, eligibleWorkspace: id))
        XCTAssertTrue(pending.owns(pending.callID))
        XCTAssertFalse(pending.owns(nil))
        XCTAssertFalse(pending.owns(UUID()), "Back or disconnect must not hang up a subsequent phone call")
    }

    func testDriverStatesHideToolsAndPrioritizeAudioAndConnectionState() {
        XCTAssertEqual(CarPlayVoiceStatus.current(connected: false, conversation: true, activity: .speaking), .connecting)
        XCTAssertEqual(CarPlayVoiceStatus.current(connected: true, conversation: false, activity: .listening), .standby)
        XCTAssertEqual(CarPlayVoiceStatus.current(connected: true, conversation: true, activity: .listening), .listening)
        XCTAssertEqual(CarPlayVoiceStatus.current(connected: true, conversation: true, activity: .checkingFiles), .thinking)
        XCTAssertEqual(CarPlayVoiceStatus.current(connected: true, conversation: true, activity: .speaking), .speaking)
    }
}

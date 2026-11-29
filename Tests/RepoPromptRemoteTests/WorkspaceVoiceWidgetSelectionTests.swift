import Foundation
import XCTest
@testable import RepoPromptRemote

final class WorkspaceVoiceWidgetSelectionTests: XCTestCase {
    func testSharedNameTracksSelectionChangesAndRemoval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("workspace.txt")
        let noWorkspace = WorkspaceVoiceWidgetSelection(workspaceName: nil)
        let first = WorkspaceVoiceWidgetSelection(workspaceName: "Garden Notes")
        let second = WorkspaceVoiceWidgetSelection(workspaceName: "Café Client")

        XCTAssertEqual(WorkspaceVoiceWidgetSelection.load(from: fileURL), noWorkspace)
        XCTAssertFalse(try noWorkspace.saveIfChanged(to: fileURL))
        XCTAssertTrue(try first.saveIfChanged(to: fileURL))
        XCTAssertEqual(WorkspaceVoiceWidgetSelection.load(from: fileURL), first)
        XCTAssertFalse(try first.saveIfChanged(to: fileURL))
        XCTAssertTrue(try second.saveIfChanged(to: fileURL))
        XCTAssertEqual(WorkspaceVoiceWidgetSelection.load(from: fileURL), second)
        XCTAssertTrue(try noWorkspace.saveIfChanged(to: fileURL))
        XCTAssertEqual(WorkspaceVoiceWidgetSelection.load(from: fileURL), noWorkspace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }
}

import Foundation

struct WorkspaceVoiceWidgetSelection: Equatable {
    static let kind = "RepoPromptRemote.StartVoice"

    let workspaceName: String?

    private static var sharedFileURL: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "RepoPromptWorkspaceVoiceAppGroup") as? String else {
            return nil
        }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("start-voice-workspace.txt")
    }

    static func load(from fileURL: URL? = sharedFileURL) -> Self {
        .init(workspaceName: fileURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) })
    }

    func saveIfChanged(to fileURL: URL? = sharedFileURL) throws -> Bool {
        guard let fileURL, Self.load(from: fileURL) != self else { return false }

        if let workspaceName {
            try Data(workspaceName.utf8).write(to: fileURL, options: .atomic)
        } else {
            try FileManager.default.removeItem(at: fileURL)
        }
        return true
    }
}

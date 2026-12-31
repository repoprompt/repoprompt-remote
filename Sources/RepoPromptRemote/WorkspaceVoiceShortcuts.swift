import AppIntents
import Foundation

enum WorkspaceVoiceLaunch {
    static let selectedWorkspaceKey = "RepoPromptRemote.selectedWorkspaceID"
    static let requestTimestampKey = "RepoPromptRemote.workspaceVoiceLaunchTimestamp"
}

struct StartWorkspaceVoiceIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Workspace Voice"
    static let openAppWhenRun = true
    @available(iOS 26.0, *) static let supportedModes: IntentModes = .foreground
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: WorkspaceVoiceLaunch.requestTimestampKey)
        return .result()
    }
}

/// Run in the main app process so Siri ends the same call as the phone UI.
struct EndWorkspaceVoiceIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "End Workspace Voice"
    @available(iOS 26.0, *) static let supportedModes: IntentModes = .background

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let voice = RemoteWorkspaceVoiceController.shared
        guard voice.isInCall else { return .result(dialog: "No Workspace Voice session is active.") }
        voice.end()
        return .result(dialog: "Workspace Voice ended on this iPhone.")
    }
}

struct RepoPromptRemoteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartWorkspaceVoiceIntent(),
            phrases: [
                "Talk to \(.applicationName)",
                "Start workspace voice in \(.applicationName)"
            ],
            shortTitle: "Start Voice",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: EndWorkspaceVoiceIntent(),
            phrases: [
                "End workspace voice in \(.applicationName)",
                "Stop talking to \(.applicationName)"
            ],
            shortTitle: "End Voice",
            systemImageName: "stop.circle"
        )
    }
}

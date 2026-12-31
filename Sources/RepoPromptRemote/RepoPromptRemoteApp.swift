import SwiftUI

@main
struct RepoPromptRemoteApp: App {
    // Either scene can launch first. Both must use one pairing, gateway and voice peer.
    @MainActor static let sharedModel = RemoteAppModel()
    @StateObject private var model = RepoPromptRemoteApp.sharedModel
    @StateObject private var voice = RemoteWorkspaceVoiceController.shared
    @UIApplicationDelegateAdaptor(RemoteNotificationDelegate.self) private var notificationDelegate

    init() {
        RemotePairingTelemetry.start()
        RemoteWorkspaceVoiceController.clearOrphanedActivities()
        Task.detached(priority: .utility) {
            // The launcher no longer needs workspace names in the shared container.
            if let group = Bundle.main.object(forInfoDictionaryKey: "RepoPromptWorkspaceVoiceAppGroup") as? String,
               let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                try? FileManager.default.removeItem(at: container.appendingPathComponent("start-voice-workspace.txt"))
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            RemoteAppSceneRoot(model: model, voice: voice)
        }
    }
}

/// Evaluates `@Observable` store reads inside a `View.body` so SwiftUI Observation
/// tracks `connectionState` and `isPaired` changes reliably across iOS 17+.
private struct RemoteAppSceneRoot: View {
    @ObservedObject var model: RemoteAppModel
    @ObservedObject var voice: RemoteWorkspaceVoiceController
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(WorkspaceVoiceLaunch.requestTimestampKey) private var voiceLaunchTimestamp: Double = 0

    var body: some View {
        RootView()
            .environmentObject(model)
            .environmentObject(voice)
            .environment(model.composerDrafts)
            .environment(model.modelShortcuts)
            .environment(model.pairingCoordinator)
            .environment(model.connectionSupervisor)
            .environment(model.sessionStore)
            .environment(model.transcriptStore)
            .environment(model.commandDispatcher)
            .environment(model.imageLoader)
            .environment(model.notificationManager)
            .background { RemoteWindowAppearance() }
            .onOpenURL { voice.requestLaunch(from: $0) }
            .onChange(of: voiceLaunchTimestamp, initial: true) { _, timestamp in
                guard timestamp != 0 else { return }
                voiceLaunchTimestamp = 0
                if (0 ... 30).contains(Date().timeIntervalSince1970 - timestamp) {
                    voice.requestLaunch()
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                model.setSceneActive(phase != .background)
                if phase == .active { voice.retryLiveActivityIfNeeded() }
            }
            .onChange(of: model.connectionState) { _, state in
                if state == .unpaired { voice.end() }
                if state == .connected { Task { await voice.retryIntentionalEnds(model: model) } }
            }
    }
}

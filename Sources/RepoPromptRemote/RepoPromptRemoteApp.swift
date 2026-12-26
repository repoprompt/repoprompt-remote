import SwiftUI
import WidgetKit

@main
struct RepoPromptRemoteApp: App {
    @StateObject private var model = RemoteAppModel()
    @StateObject private var voice = RemoteWorkspaceVoiceController()
    @UIApplicationDelegateAdaptor(RemoteNotificationDelegate.self) private var notificationDelegate

    init() {
        RemotePairingTelemetry.start()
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
            .onChange(of: scenePhase) { _, phase in
                model.setSceneActive(phase != .background)
            }
            .onChange(of: model.connectionState) { _, state in
                if state == .unpaired { voice.end() }
            }
            .onChange(of: model.isPaired, initial: true) { _, isPaired in
                if !isPaired { WorkspaceVoiceWidgetSelection(workspaceName: nil).publishToWidget() }
            }
    }
}

extension WorkspaceVoiceWidgetSelection {
    func publishToWidget() {
        saveIfChangedInBackground { didChange in
            guard didChange else { return }
            WidgetCenter.shared.reloadTimelines(ofKind: Self.kind)
        }
    }
}

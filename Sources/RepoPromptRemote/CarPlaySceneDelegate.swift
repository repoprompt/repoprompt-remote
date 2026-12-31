import AVFoundation
import CarPlay
import Combine
import Observation
import RepoPromptRemoteProtocol

/// Project only driver-safe states. Never put workspace names, tool output or errors on the head unit.
enum CarPlayVoiceStatus: String, CaseIterable {
    case connecting = "Connecting"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
    case standby = "Microphone off"

    static func current(
        connected: Bool, conversation: Bool, activity: RemoteWorkspaceVoiceActivity?
    ) -> Self {
        guard connected else { return .connecting }
        guard conversation else { return .standby }
        switch activity {
        case .listening, nil: return .listening
        case .speaking: return .speaking
        default: return .thinking
        }
    }

    var symbol: String {
        switch self {
        case .connecting: "antenna.radiowaves.left.and.right"
        case .listening: "mic.fill"
        case .thinking: "ellipsis.bubble.fill"
        case .speaking: "waveform"
        case .standby: "mic.slash.fill"
        }
    }
}

/// Bind the driver's tap to one workspace and one call, even across a pending template push.
struct CarPlayVoiceRequest {
    let workspaceID: UUID
    var resumeID: UUID?
    let callID = UUID()
    private(set) var started = false

    mutating func begin(visible: Bool, eligibleWorkspace: UUID?) -> Bool {
        guard visible, !started, eligibleWorkspace == workspaceID else { return false }
        started = true
        return true
    }

    func owns(_ activeCall: UUID?) -> Bool { started && callID == activeCall }
}

@available(iOS 26.4, *)
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPInterfaceControllerDelegate {
    private let model = RepoPromptRemoteApp.sharedModel
    private let voice = RemoteWorkspaceVoiceController.shared
    private var controller: CPInterfaceController?
    private var root: CPListTemplate?
    private var controls: CPVoiceControlTemplate?
    private var request: CarPlayVoiceRequest?
    private var active = false
    private var subscriptions = Set<AnyCancellable>()
    private var lastDetail: String?
    private var previousID: UUID?
    private var queriedWorkspace: UUID?
    private var historyTask: Task<Void, Never>?
    private var notice: String?

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
    ) {
        controller = interfaceController
        interfaceController.delegate = self
        let list = CPListTemplate(title: "RepoPrompt", sections: [])
        root = list
        refresh()
        interfaceController.setRootTemplate(list, animated: false, completion: nil)
        voice.objectWillChange.sink { [weak self] _ in
            // Published emits before mutation. Read the final state on the next main turn.
            Task { @MainActor in self?.refresh() }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.refresh() } }
            .store(in: &subscriptions)
        observeAccess()
        if scene.activationState == .foregroundActive { sceneDidBecomeActive(scene) }
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        guard controller === interfaceController else { return }
        deactivate()
        interfaceController.delegate = nil
        subscriptions.removeAll()
        controller = nil
        root = nil
        lastDetail = nil
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        active = true
        model.setCarPlaySceneActive(true)
        refresh()
    }

    func sceneWillResignActive(_ scene: UIScene) { deactivate() }
    func sceneDidEnterBackground(_ scene: UIScene) { deactivate() }
    func sceneDidDisconnect(_ scene: UIScene) { deactivate() }

    private func deactivate() {
        active = false
        updateHistory(nil)
        finish()
        model.setCarPlaySceneActive(false)
    }

    private func observeAccess() {
        guard controller != nil else { return }
        withObservationTracking {
            _ = eligibleScope
            _ = model.isPaired
            _ = model.canControlChat
            _ = model.workspaces
            _ = model.agentCatalogMetadata
            _ = model.connectionState
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.refresh()
                self?.observeAccess()
            }
        }
    }

    private var eligibleScope: RemoteWorkspaceVoiceController.Scope? {
        guard model.isPaired, AVAudioApplication.shared.recordPermission == .granted,
              let selected = UserDefaults.standard.string(forKey: WorkspaceVoiceLaunch.selectedWorkspaceKey),
              let workspace = model.workspaces.first(where: { $0.workspaceID == selected }),
              let scope = RemoteWorkspaceVoiceController.Scope(workspace),
              model.workspaceVoiceUnavailableReason(for: scope.id) == nil
        else { return nil }
        return scope
    }

    private var canStart: Bool {
        active && !voice.isInCall && !voice.isEnding && !voice.audioBlocked && eligibleScope != nil
    }

    private func updateHistory(_ scope: RemoteWorkspaceVoiceController.Scope?) {
        guard queriedWorkspace != scope?.id else { return }
        historyTask?.cancel()
        queriedWorkspace = scope?.id
        previousID = nil
        lastDetail = nil
        guard let scope else { return }
        historyTask = Task { [weak self, voice, model] in
            let saved = try? await voice.discoverRecovery(in: scope, model: model)
            guard !Task.isCancelled, let self, queriedWorkspace == scope.id else { return }
            previousID = saved?.id
            lastDetail = nil
            refresh()
        }
    }

    private func refresh() {
        guard let root else { return }
        updateHistory(canStart && model.agentCatalogMetadata?.supportsWorkspaceVoiceRecovery == true ? eligibleScope : nil)
        if let request, request.started {
            guard request.owns(voice.activeCallID) else {
                if case .failed = voice.phase { notice = "Couldn’t connect. Try again when parked." }
                finish()
                return
            }
            guard model.isPaired, model.workspaceVoiceUnavailableReason(for: request.workspaceID) == nil
            else { finish(); return }
            let status = CarPlayVoiceStatus.current(
                connected: voice.phase == .connected, conversation: voice.audioMode == .conversation,
                activity: voice.activity
            )
            if controls?.activeStateIdentifier != status.rawValue {
                controls?.activateVoiceControlState(withIdentifier: status.rawValue)
            }
            return
        }
        let detail: String
        if voice.isInCall { detail = "Voice is active on iPhone" }
        else if voice.isEnding { detail = "Ending conversation" }
        else if model.connectionState == .discovering { detail = "Connecting to Mac" }
        else if !canStart { detail = "Finish setup on iPhone when parked" }
        else { detail = notice ?? "Use the workspace selected on iPhone" }
        guard lastDetail != detail else { return }
        lastDetail = detail
        let item = CPListItem(text: "Start Workspace Voice", detailText: detail, image: UIImage(systemName: "waveform"))
        item.isEnabled = canStart
        item.handler = { [weak self] _, completion in
            self?.showControls()
            completion()
        }
        var items = [item]
        if let previousID, let queriedWorkspace {
            let resume = CPListItem(text: "Continue previous conversation", detailText: nil, image: UIImage(systemName: "arrow.uturn.forward"))
            resume.handler = { [weak self] _, completion in
                if let self, self.queriedWorkspace == queriedWorkspace, self.previousID == previousID,
                   self.eligibleScope?.id == queriedWorkspace {
                    self.showControls(resumeID: previousID)
                }
                completion()
            }
            items.append(resume)
        }
        root.updateSections([CPListSection(items: items)])
    }

    private func showControls(resumeID: UUID? = nil) {
        guard let controller, controls == nil, canStart, let scope = eligibleScope else { refresh(); return }
        notice = nil
        let pending = CarPlayVoiceRequest(workspaceID: scope.id, resumeID: resumeID)
        let template = makeTemplate(for: pending)
        controls = template
        request = pending
        template.activateVoiceControlState(withIdentifier: CarPlayVoiceStatus.connecting.rawValue)
        controller.pushTemplate(template, animated: true) { [weak self] success, _ in
            guard !success, self?.request?.callID == pending.callID else { return }
            self?.finish(pop: false)
        }
    }

    func makeTemplate(for pending: CarPlayVoiceRequest) -> CPVoiceControlTemplate {
        let states = CarPlayVoiceStatus.allCases.map { status in
            let state = CPVoiceControlState(identifier: status.rawValue, titleVariants: [status.rawValue],
                                            image: UIImage(systemName: status.symbol), repeats: false)
            // Xcode 26.3 still builds the ordinary, non-CarPlay CI configuration.
            #if compiler(>=6.3)
            let end = CPButton(image: UIImage(systemName: "stop.circle.fill") ?? UIImage()) { [weak self] _ in
                guard self?.request?.callID == pending.callID else { return }
                self?.finish()
            }
            end.title = "End"
            state.actionButtons = [end]
            if status != .connecting {
                let resume = status == .standby
                let toggle = CPButton(image: UIImage(systemName: resume ? "mic.fill" : "mic.slash.fill") ?? UIImage()) { [weak self] _ in
                    guard let self, active, request?.callID == pending.callID,
                          request?.owns(voice.activeCallID) == true else { return }
                    if resume { voice.resume() } else { voice.pause() }
                }
                toggle.title = resume ? "Resume" : "Pause"
                state.actionButtons = [toggle, end]
            }
            #endif
            return state
        }
        return CPVoiceControlTemplate(voiceControlStates: states)
    }

    func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        // A push can finish after deactivation cancelled its pending request.
        guard aTemplate === controls else {
            if aTemplate is CPVoiceControlTemplate, controller?.topTemplate === aTemplate {
                controller?.popToRootTemplate(animated: false, completion: nil)
            }
            return
        }
        guard request?.started == false else { return }
        guard canStart, let scope = eligibleScope,
              request?.begin(visible: active, eligibleWorkspace: scope.id) == true, let request
        else { finish(); return }
        voice.start(in: scope, model: model, resume: request.resumeID, carPlayCallID: request.callID)
        refresh()
    }

    func templateWillDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        if aTemplate === controls { finish(pop: false) }
    }

    private func finish(pop: Bool = true) {
        guard let template = controls else { return }
        let owned = request?.owns(voice.activeCallID) == true
        controls = nil
        request = nil
        if owned { voice.end() }
        if pop, controller?.topTemplate === template {
            controller?.popToRootTemplate(animated: false, completion: nil)
        }
        refresh()
    }
}

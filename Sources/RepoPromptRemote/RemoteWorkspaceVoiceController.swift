import ActivityKit
import AVFoundation
import Combine
import RepoPromptIrohTransport
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import SwiftUI
import UIKit
import WebRTC

enum RemoteWorkspaceVoiceConnectionError: LocalizedError {
    case macUnavailable
    case microphoneDenied
    case peerUnavailable
    case timedOut
    case endedByMac(String?)

    var errorDescription: String? {
        switch self {
        case .macUnavailable: "Workspace Voice needs a connection to the paired Mac."
        case .microphoneDenied: "Allow microphone access for RepoPrompt Remote in Settings."
        case .peerUnavailable: "Could not connect the microphone and speaker to Codex voice."
        case .timedOut: "Workspace Voice took too long to connect."
        case let .endedByMac(message): message ?? "The Mac ended the voice call."
        }
    }
}

@MainActor
final class RemoteWorkspaceVoiceController: ObservableObject {
    static let shared = RemoteWorkspaceVoiceController()

    static func clearOrphanedActivities() {
        // Snapshot before any new call starts; never reattach to a dead process's call.
        let orphaned = Activity<WorkspaceVoiceActivityAttributes>.activities
        Task {
            for activity in orphaned {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    struct Scope: Identifiable {
        let id: UUID
        let name: String

        init?(_ workspace: RemoteWorkspaceSummary) {
            guard let id = UUID(uuidString: workspace.workspaceID) else { return nil }
            self.id = id
            name = workspace.name
        }
    }

    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    enum AudioMode: Equatable {
        case conversation, standby, announcement
    }

    @Published private(set) var audioMode: AudioMode = .standby {
        didSet { if oldValue != audioMode { publishLiveActivityStatus() } }
    }
    @Published private(set) var audioMessage: String?
    @Published private(set) var audioBlocked = false
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var scope: Scope?
    @Published private(set) var transcript: [RemoteWorkspaceVoiceLine] = []
    @Published private(set) var activity: RemoteWorkspaceVoiceActivity?
    @Published private(set) var workingChatID: UUID?
    @Published private(set) var connectionMessage: String?
    @Published private(set) var isEnding = false
    @Published private(set) var launchRequestedAt: Date?
    @Published private(set) var recovery: RemoteWorkspaceVoiceRecovery?
    @Published private(set) var recoveryWorkspaceID: UUID?
    @Published private(set) var recoveryError: String?

    private var clientInstanceID = UUID()
    private var activeSupportsRecovery = false
    private var activeDeviceID: String?
    private let pendingEnds = RemoteWorkspaceVoicePendingEnds()

    private weak var model: RemoteAppModel?
    private(set) var activeCallID: UUID? {
        didSet { if activeCallID == nil { isCarPlayCall = false } }
    }
    private var isCarPlayCall = false
    private var operation: Task<Void, Never>?
    private var peer: RemoteWorkspaceVoicePeer?
    private var liveActivity: Activity<WorkspaceVoiceActivityAttributes>?
    private var glanceUpdates = WorkspaceVoiceGlanceUpdates()
    private var liveUpdateTask: Task<Void, Never>?
    private var mayPublishLiveActivity = false
    private var hasConfirmedVoiceMedia = false
    private var initialConversationRequested = false
    private var lastReadyContact: ContinuousClock.Instant?
    private var interrupted = false
    private var otherCapture = false
    private var observers: Set<AnyCancellable> = []
    private var handoff = WorkspaceVoiceHandoff()
    private var handoffTail: Task<Void, Never>?
    private var audioLeaseCheck: Task<Void, Never>?
    private let prompt = WorkspaceVoicePrompt()
    private var updates = WorkspaceVoiceUpdates()
    private var queuedNotice: (WorkspaceVoiceUpdates.Observation, WorkspaceVoiceUpdates.Notice, ContinuousClock.Instant)?

    var isInCall: Bool { activeCallID != nil }

    init() {
        observe(AVAudioSession.interruptionNotification) { voice, note in
            guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: value) else { return }
            voice.interrupted = type == .began
            voice.audioBlocked = voice.interrupted || voice.otherCapture
            if type == .began { voice.pause(message: "Audio interrupted. Resume when you’re ready.") }
            // Never honor shouldResume for microphone capture.
        }
        observe(AVAudioSession.routeChangeNotification) { voice, note in
            guard let value = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: value),
                  reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory
            else { return }
            if voice.audioMode != .standby || voice.initialConversationRequested {
                voice.pause(message: "Audio route changed. Resume to use the current route.")
            }
        }
        for event in [AVAudioSession.mediaServicesWereLostNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observe(event) { voice, _ in
                guard voice.isInCall else { return }
                voice.finish(.failed("iOS reset its audio services. Start Workspace Voice again."))
            }
        }
        observe(UIApplication.willResignActiveNotification) { voice, _ in
            voice.stopPrompt()
        }
        observe(UIApplication.didEnterBackgroundNotification) { voice, _ in
            voice.stopPrompt()
            guard !voice.isCarPlayCall else { return }
            voice.initialConversationRequested = false
            if voice.audioMode != .conversation { voice.lastReadyContact = nil }
        }
        observe(UIApplication.willEnterForegroundNotification) { voice, _ in
            // A live conversation may have continued using real background audio. Don't
            // trust a cached connected state if polling stopped while we were away.
            if voice.audioMode == .conversation, !voice.hasFreshVoiceContact {
                voice.pause(message: "Voice connection needs to be checked. Resume after it reconnects.")
            }
            if voice.audioMode != .conversation { voice.lastReadyContact = nil }
        }
    }

    private func observe(_ event: Notification.Name, handle: @escaping (RemoteWorkspaceVoiceController, Notification) -> Void) {
        NotificationCenter.default.publisher(for: event)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self else { return }
                handle(self, note)
            }
            .store(in: &observers)
    }

    func requestLaunch(from url: URL) {
        guard WorkspaceVoiceLaunchLink.matches(url) else { return }
        requestLaunch()
    }

    func requestLaunch() {
        launchRequestedAt = Date()
    }

    func consumeLaunchRequest() -> Bool {
        guard let requested = launchRequestedAt else { return false }
        launchRequestedAt = nil
        return (0 ... 30).contains(Date().timeIntervalSince(requested))
    }

    func loadRecovery(in scope: Scope, model: RemoteAppModel) async {
        guard !isInCall, !isEnding else { return }
        recovery = nil
        recoveryWorkspaceID = scope.id
        recoveryError = nil
        guard model.workspaceVoiceUnavailableReason(for: scope.id) == nil,
              model.agentCatalogMetadata?.supportsWorkspaceVoiceRecovery == true
        else { return }
        do {
            let found = try await discoverRecovery(in: scope, model: model)
            guard !Task.isCancelled, !isInCall, recoveryWorkspaceID == scope.id else { return }
            recovery = found
        } catch {
            guard !Task.isCancelled, !isInCall, recoveryWorkspaceID == scope.id else { return }
            recoveryError = error.localizedDescription
        }
    }

    func dismissRecovery(in scope: Scope, model: RemoteAppModel) async {
        guard let recovery, recoveryWorkspaceID == scope.id, !isInCall, !isEnding else { return }
        isEnding = true
        defer { isEnding = false }
        do {
            _ = try await model.workspaceVoice(.init(action: .dismissRecovery, callID: recovery.id, workspaceID: scope.id))
            if self.recovery?.id == recovery.id { self.recovery = nil }
            recoveryError = nil
        } catch {
            recoveryError = error.localizedDescription
        }
    }

    private func discoverRecovery(in scope: Scope, model: RemoteAppModel) async throws -> RemoteWorkspaceVoiceRecovery? {
        try await flushIntentionalEnds(model: model)
        return try await model.workspaceVoice(.init(
            action: .recovery, callID: UUID(), workspaceID: scope.id, clientInstanceID: clientInstanceID
        )).recovery
    }

    func retryIntentionalEnds(model: RemoteAppModel) async {
        try? await flushIntentionalEnds(model: model)
    }

    private func flushIntentionalEnds(model: RemoteAppModel) async throws {
        guard let deviceID = model.pairingCoordinator.storedCredential?.deviceID else { return }
        for end in pendingEnds.forDevice(deviceID) {
            guard model.pairingCoordinator.storedCredential?.deviceID == deviceID else { return }
            _ = try await model.workspaceVoice(.init(action: .end, callID: end.callID, workspaceID: end.workspaceID))
            pendingEnds.remove(end)
        }
    }

    func start(
        in scope: Scope, model: RemoteAppModel, saveForRecovery: Bool = false,
        resume: UUID? = nil, carPlayCallID: UUID? = nil
    ) {
        guard !isInCall, !isEnding else { return }
        if let reason = model.workspaceVoiceUnavailableReason(for: scope.id) {
            phase = .failed(reason)
            return
        }

        let callID = carPlayCallID ?? UUID()
        let supportsRecovery = model.agentCatalogMetadata?.supportsWorkspaceVoiceRecovery == true
        guard resume == nil || supportsRecovery else { return }
        activeSupportsRecovery = supportsRecovery && (saveForRecovery || resume != nil)
        let deviceID = model.pairingCoordinator.storedCredential?.deviceID
        activeDeviceID = deviceID
        self.scope = scope
        self.model = model
        isCarPlayCall = carPlayCallID != nil
        activeCallID = callID
        phase = .connecting
        transcript = []
        activity = nil
        workingChatID = nil
        connectionMessage = nil
        audioMessage = nil
        initialConversationRequested = true
        model.setVoiceConnectionNeeded(true)
        operation = Task { [weak self, weak model] in
            guard let self, let model else { return }
            do {
                if supportsRecovery {
                    let found = try await discoverRecovery(in: scope, model: model)
                    try Task.checkCancellation()
                    if let found, found.id != resume {
                        // Includes launches from shortcuts and widgets. Don't activate the microphone.
                        activeCallID = nil
                        recoveryWorkspaceID = scope.id
                        recovery = found
                        recoveryError = nil
                        phase = .idle
                        model.setVoiceConnectionNeeded(false)
                        return
                    }
                    if resume != nil, found == nil {
                        recovery = nil
                        throw RemoteWorkspaceVoiceConnectionError.endedByMac("The interrupted conversation is no longer available.")
                    }
                }
                recovery = nil
                recoveryError = nil
                try await run(
                    callID: callID, scope: scope, model: model, supportsRecovery: supportsRecovery,
                    saveForRecovery: saveForRecovery, resume: resume, deviceID: deviceID
                )
            } catch {
                guard self.activeCallID == callID else { return }
                finish(.failed(error.localizedDescription))
            }
        }
    }

    func pause() {
        pause(message: nil)
    }

    func resume() {
        guard audioMode != .conversation else { return }
        stopPrompt()
        guard let peer, phase == .connected, peer.connectionState == .connected, hasFreshVoiceContact else {
            audioMessage = "Waiting for the voice connection. Try Resume again when it reconnects."
            return
        }
        beginConversation(with: peer)
    }

    /// Call before another in-app capture owner starts, and clear only after it stops.
    /// Clearing this block never arms Workspace Voice. No current Remote UI owns a recorder.
    func setOtherCaptureActive(_ active: Bool) {
        otherCapture = active
        audioBlocked = interrupted || active
        if active { pause(message: "Another recording is using audio. Resume when you’re ready.") }
    }

    private var hasFreshVoiceContact: Bool {
        guard let lastReadyContact else { return false }
        return ContinuousClock().now - lastReadyContact < .seconds(3)
    }

    private func beginConversation(with peer: RemoteWorkspaceVoicePeer) {
        initialConversationRequested = false
        let rtc = RTCAudioSession.sharedInstance()
        guard !audioBlocked, isCarPlayCall || UIApplication.shared.applicationState == .active,
              rtc.session.promptStyle != .none, !rtc.isActive else {
            audioMessage = "Audio isn’t available yet. Try Resume when it’s free."
            return
        }
        queuedNotice = nil
        audioMessage = nil
        audioMode = .conversation
        peer.setConversationAudio(true)
        audioLeaseCheck?.cancel()
        audioLeaseCheck = Task { [weak self] in
            let clock = ContinuousClock()
            while let last = self?.lastReadyContact, !Task.isCancelled {
                let deadline = last + .seconds(6)
                if clock.now >= deadline {
                    self?.pause(message: "Voice status is stale. Resume after it reconnects.")
                    return
                }
                // A status RPC can hang while ICE still reports connected. Track the
                // last confirmed contact independently of that in-flight request.
                do { try await clock.sleep(until: deadline) } catch { return }
            }
        }
    }

    private func pause(message: String?) {
        guard isInCall else { return }
        initialConversationRequested = false
        audioLeaseCheck?.cancel()
        audioLeaseCheck = nil
        handoffTail?.cancel()
        handoffTail = nil
        handoff = .init()
        peer?.setConversationAudio(false)
        stopPrompt()
        if audioMode != .standby { audioMode = .standby }
        audioMessage = message
    }

    private func stopPrompt() {
        guard audioMode == .announcement else { return }
        prompt.stop()
        if audioMode != .standby { audioMode = .standby }
    }

    private func receiveRealtime(_ data: Data) {
        guard audioMode == .conversation, peer?.connectionState == .connected else { return }
        switch handoff.receive(data, now: .now) {
        case .none: break
        case .cancelTail:
            handoffTail?.cancel()
            handoffTail = nil
        case .pauseAfterTail:
            handoffTail?.cancel()
            // The server drained its buffer; allow a short tail for the receiver jitter buffer.
            handoffTail = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                self?.pause(message: "Handoff heard. Resume when you want to talk again.")
            }
        }
    }

    private func checkForUpdate(in model: RemoteAppModel, scope: Scope) {
        guard !isCarPlayCall else { return }
        let chat = model.snapshot?.sessions.first { chat in
            chat.sessionID == workingChatID && UUID(uuidString: chat.workspaceID) == scope.id
        }
        let observation = chat.map { chat in
            WorkspaceVoiceUpdates.Observation(chatID: chat.sessionID, state: chat.runState,
                interactionID: chat.pendingInteraction?.id, interactionKind: chat.pendingInteraction?.kind)
        }
        let notice = updates.observe(observation)
        guard audioMode != .conversation else { return }
        if let notice, let observation {
            queuedNotice = (observation, notice, .now + .seconds(30))
        }
        guard let (source, notice, expiry) = queuedNotice else { return }
        guard source == observation, ContinuousClock().now < expiry else {
            queuedNotice = nil
            return
        }
        guard audioMode == .standby, !audioBlocked,
              UIApplication.shared.applicationState == .active else { return }
        if prompt.play(notice.speech, onFinish: { [weak self] in self?.audioMode = .standby }) {
            queuedNotice = nil
            audioMode = .announcement
        }
    }

    func end() {
        finish(.idle, intentional: true)
    }

    private func finish(_ nextPhase: Phase, intentional: Bool = false) {
        guard let callID = activeCallID, let scope else {
            if !isEnding { phase = nextPhase }
            return
        }
        activeCallID = nil
        mayPublishLiveActivity = false
        hasConfirmedVoiceMedia = false
        liveUpdateTask?.cancel()
        liveUpdateTask = nil
        if let activity = liveActivity {
            liveActivity = nil
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        operation?.cancel()
        operation = nil
        stopPrompt()
        audioLeaseCheck?.cancel()
        audioLeaseCheck = nil
        handoffTail?.cancel()
        handoffTail = nil
        handoff = .init()
        peer?.close()
        peer = nil
        initialConversationRequested = false
        lastReadyContact = nil
        updates = .init()
        queuedNotice = nil
        audioMode = .standby
        audioMessage = nil
        activity = nil
        workingChatID = nil
        connectionMessage = nil
        phase = nextPhase
        let model = model
        let supportsRecovery = activeSupportsRecovery
        let deviceID = activeDeviceID
        activeDeviceID = nil
        activeSupportsRecovery = false
        // Failure is not hangup. A new idle client epoch can discover the checkpoint
        // even if the Mac has not yet expired this phone's prior peer lease.
        clientInstanceID = UUID()
        guard intentional || !supportsRecovery else {
            model?.setVoiceConnectionNeeded(false)
            return
        }
        if supportsRecovery, let deviceID {
            pendingEnds.add(.init(deviceID: deviceID, callID: callID, workspaceID: scope.id, createdAt: Date()))
        }
        isEnding = true
        Task { [weak self, weak model] in
            if let model {
                if supportsRecovery { await self?.retryIntentionalEnds(model: model) }
                else { _ = try? await model.workspaceVoice(.init(action: .end, callID: callID, workspaceID: scope.id)) }
                model.setVoiceConnectionNeeded(false)
            }
            self?.isEnding = false
        }
    }

    private func run(
        callID: UUID, scope: Scope, model: RemoteAppModel, supportsRecovery: Bool,
        saveForRecovery: Bool, resume: UUID?, deviceID: String?
    ) async throws {
        guard model.pairingCoordinator.storedCredential?.deviceID == deviceID
        else { throw RemoteWorkspaceVoiceConnectionError.macUnavailable }
        if isCarPlayCall {
            guard AVAudioApplication.shared.recordPermission == .granted else {
                throw RemoteWorkspaceVoiceConnectionError.microphoneDenied
            }
        } else if !(await AVAudioApplication.requestRecordPermission()) {
            throw RemoteWorkspaceVoiceConnectionError.microphoneDenied
        }
        try Task.checkCancellation()

        mayPublishLiveActivity = true
        retryLiveActivityIfNeeded()
        let peer = RemoteWorkspaceVoicePeer()
        self.peer = peer
        peer.onEvent = { [weak self] data in self?.receiveRealtime(data) }
        peer.onMediaLost = { [weak self] in
            guard let self, activeCallID == callID, phase == .connected else { return }
            lastReadyContact = nil
            phase = .connecting
            pause(message: "Voice connection dropped. Resume after it reconnects.")
            publishLiveActivityStatus()
        }
        peer.onAudioFailure = { [weak self] in
            guard let self, activeCallID == callID, audioMode == .conversation else { return }
            pause(message: "iOS couldn’t start voice audio. Resume when audio is available.")
        }
        let offer = try await peer.makeOffer(carPlay: isCarPlayCall)
        try Task.checkCancellation()
        guard model.pairingCoordinator.storedCredential?.deviceID == deviceID
        else { throw RemoteWorkspaceVoiceConnectionError.macUnavailable }
        var status = try await model.workspaceVoice(.init(
            action: resume == nil ? .start : .resume, callID: callID, workspaceID: scope.id, offerSDP: offer,
            clientInstanceID: supportsRecovery ? clientInstanceID : nil, recoveryID: resume,
            saveForRecovery: supportsRecovery && resume == nil ? saveForRecovery : nil
        ))

        let clock = ContinuousClock()
        let setupDeadline = clock.now + .seconds(50)
        var mediaDeadline: ContinuousClock.Instant?
        var lastContact = clock.now
        var receivedAnswer = false
        var statusConfirmed = true
        var hasConnected = false

        while true {
            try Task.checkCancellation()
            guard model.pairingCoordinator.storedCredential?.deviceID == deviceID
            else { throw RemoteWorkspaceVoiceConnectionError.macUnavailable }
            switch status.phase {
            case .ready:
                if connectionMessage != nil { connectionMessage = nil }
                if !receivedAnswer {
                    guard let answer = status.answerSDP else { throw RemoteGatewayError.invalidResponse }
                    try await peer.accept(answer: answer)
                    try Task.checkCancellation()
                    receivedAnswer = true
                    mediaDeadline = clock.now + .seconds(12)
                }
                if transcript != status.lines { transcript = status.lines }
                if activity != status.activity { activity = status.activity }
                if workingChatID != status.workingChatID { workingChatID = status.workingChatID }
            case .connecting:
                if connectionMessage != status.message { connectionMessage = status.message }
            case .ended:
                finish(.idle)
                return
            case .failed:
                throw RemoteWorkspaceVoiceConnectionError.endedByMac(status.message)
            }

            switch peer.connectionState {
            case .connected where statusConfirmed && status.phase == .ready && receivedAnswer:
                if phase != .connected { phase = .connected }
                hasConnected = true
                hasConfirmedVoiceMedia = true
                mediaDeadline = nil
                lastReadyContact = lastContact
                if initialConversationRequested { beginConversation(with: peer) }
                checkForUpdate(in: model, scope: scope)
            case .failed, .closed:
                throw RemoteWorkspaceVoiceConnectionError.peerUnavailable
            default:
                lastReadyContact = nil
                if hasConnected || peer.connectionState == .disconnected {
                    if mediaDeadline == nil { mediaDeadline = clock.now + .seconds(12) }
                    if phase != .connecting { phase = .connecting }
                    if initialConversationRequested || audioMode != .standby {
                        pause(message: "Voice connection dropped. Resume after it reconnects.")
                    }
                }
            }
            if (!receivedAnswer && clock.now > setupDeadline) || (mediaDeadline.map { clock.now > $0 } == true) {
                throw RemoteWorkspaceVoiceConnectionError.timedOut
            }
            publishLiveActivityStatus()
            try await Task.sleep(for: phase == .connected ? .milliseconds(600) : .milliseconds(350))

            do {
                status = try await model.workspaceVoice(.init(action: .status, callID: callID, workspaceID: scope.id))
                lastContact = clock.now
                statusConfirmed = true
            } catch {
                statusConfirmed = false
                if !Self.isTransient(error) || clock.now - lastContact >= .seconds(15) { throw error }
            }
        }
    }

    private var glanceStatus: WorkspaceVoiceGlanceStatus {
        .init(
            mediaReady: phase == .connected && hasFreshVoiceContact && peer?.connectionState == .connected,
            hasConnected: hasConfirmedVoiceMedia,
            isMuted: audioMode != .conversation
        )
    }

    /// ActivityKit can reject a local request if the phone locks during voice setup.
    /// A foreground transition can retry for this call but never launches another call.
    func retryLiveActivityIfNeeded() {
        guard mayPublishLiveActivity, liveActivity == nil, ActivityAuthorizationInfo().areActivitiesEnabled else {
            return
        }
        glanceUpdates = WorkspaceVoiceGlanceUpdates()
        let status = glanceStatus
        let staleDate = glanceUpdates.staleDateForUpdate(status, now: .now)
        liveActivity = try? Activity.request(
            attributes: WorkspaceVoiceActivityAttributes(),
            content: ActivityContent(state: .init(status: status), staleDate: staleDate),
            pushType: nil
        )
    }

    private func publishLiveActivityStatus() {
        guard let liveActivity else { return }
        let status = glanceStatus
        guard let staleDate = glanceUpdates.staleDateForUpdate(status, now: .now) else { return }
        let content = ActivityContent(state: WorkspaceVoiceActivityAttributes.ContentState(status: status), staleDate: staleDate)
        // Don't block voice signaling on ActivityKit. Serialize delivery and drop superseded
        // updates that haven't started so an older audio state can't follow a newer one.
        let previous = liveUpdateTask
        previous?.cancel()
        liveUpdateTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await liveActivity.update(content)
        }
    }


    static func isTransient(_ error: Error) -> Bool {
        if error is URLError || error is TransportError { return true }
        if let voiceError = error as? RemoteWorkspaceVoiceConnectionError {
            switch voiceError {
            case .macUnavailable:
                return true
            case .microphoneDenied, .peerUnavailable, .timedOut, .endedByMac:
                return false
            }
        }
        if let gatewayError = error as? RemoteGatewayError,
           case let .requestRejected(response) = gatewayError
        {
            return response.retryable == true
        }
        return false
    }
}

/// Store only pairing/call/workspace IDs for an explicit End. A dropped End must not
/// reappear as an interrupted conversation after the phone's own process restarts.
@MainActor
struct RemoteWorkspaceVoicePendingEnds {
    struct Entry: Codable, Equatable {
        let deviceID: String
        let callID: UUID
        let workspaceID: UUID
        let createdAt: Date
    }

    var defaults: UserDefaults = .standard
    private let key = "RepoPromptRemote.voicePendingEnds.v1"

    private var entries: [Entry] {
        get {
            guard let data = defaults.data(forKey: key) else { return [] }
            return ((try? JSONDecoder().decode([Entry].self, from: data)) ?? []).filter {
                (0 ..< 48 * 60 * 60).contains(Date().timeIntervalSince($0.createdAt))
            }
        }
        nonmutating set {
            if newValue.isEmpty { defaults.removeObject(forKey: key) }
            else { defaults.set(try? JSONEncoder().encode(newValue), forKey: key) }
        }
    }

    func add(_ entry: Entry) {
        entries = Array((entries.filter { $0.callID != entry.callID } + [entry]).suffix(16))
    }

    func remove(_ entry: Entry) { entries = entries.filter { $0 != entry } }
    func forDevice(_ id: String) -> [Entry] {
        let active = entries
        entries = active
        return active.filter { $0.deviceID == id }
    }
}

@MainActor
private final class RemoteWorkspaceVoicePeer: NSObject, RTCDataChannelDelegate, RTCAudioSessionDelegate, RTCPeerConnectionDelegate {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let session = RTCAudioSession.sharedInstance()
        session.useManualAudio = true
        session.isAudioEnabled = false
        return RTCPeerConnectionFactory()
    }()

    private var peer: RTCPeerConnection?
    private var microphone: RTCAudioTrack?
    private var events: RTCDataChannel?

    var onEvent: ((Data) -> Void)?
    var onAudioFailure: (() -> Void)?
    var onMediaLost: (() -> Void)?
    var connectionState: RTCPeerConnectionState { peer?.connectionState ?? .closed }

    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, buffer.data.count <= 64 * 1024 else { return }
        let data = buffer.data
        DispatchQueue.main.async { [weak self] in self?.onEvent?(data) }
    }

    nonisolated func audioSessionDidBeginInterruption(_ session: RTCAudioSession) {
        // Close the WebRTC gate on its notification thread before an interruption-end
        // callback can restart the audio unit. The controller updates state on main.
        session.isAudioEnabled = false
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        switch newState {
        case .disconnected, .failed, .closed:
            DispatchQueue.main.async { [weak self] in self?.onMediaLost?() }
        default: break
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    nonisolated func audioSession(_ audioSession: RTCAudioSession, failedToSetActive active: Bool, error: Error) {
        if active { reportAudioFailure() }
    }

    nonisolated func audioSession(_ audioSession: RTCAudioSession, audioUnitStartFailedWithError error: Error) {
        reportAudioFailure()
    }

    private nonisolated func reportAudioFailure() {
        DispatchQueue.main.async { [weak self] in self?.onAudioFailure?() }
    }

    func makeOffer(carPlay: Bool) async throws -> String {
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let factory = Self.factory
        // Configure every call so a CarPlay audio route never leaks into a later phone call.
        let audio = RTCAudioSessionConfiguration()
        audio.category = AVAudioSession.Category.playAndRecord.rawValue
        audio.mode = (carPlay ? AVAudioSession.Mode.default : .voiceChat).rawValue
        if carPlay {
            audio.categoryOptions = []
        } else {
            audio.categoryOptions.insert(.defaultToSpeaker)
        }
        RTCAudioSessionConfiguration.setWebRTC(audio)
        guard let peer = factory.peerConnection(with: configuration, constraints: constraints, delegate: self) else {
            throw RemoteWorkspaceVoiceConnectionError.peerUnavailable
        }
        self.peer = peer

        let source = factory.audioSource(with: constraints)
        let microphone = factory.audioTrack(with: source, trackId: "repoprompt-microphone")
        microphone.isEnabled = false
        self.microphone = microphone
        guard peer.add(microphone, streamIds: ["workspace-voice"]) != nil,
              let events = peer.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
        else { throw RemoteWorkspaceVoiceConnectionError.peerUnavailable }
        self.events = events
        events.delegate = self
        RTCAudioSession.sharedInstance().add(self)

        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            peer.offer(for: constraints) { description, error in
                if let description { continuation.resume(returning: description) }
                else { continuation.resume(throwing: error ?? RemoteWorkspaceVoiceConnectionError.peerUnavailable) }
            }
        }
        try await peer.setLocalDescription(offer)
        // The signaling RPC exchanges one offer and answer. Include gathered
        // candidates in the offer without waiting indefinitely for a slow interface.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while peer.iceGatheringState != .complete, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let sdp = peer.localDescription?.sdp else {
            throw RemoteWorkspaceVoiceConnectionError.peerUnavailable
        }
        return sdp
    }

    func accept(answer: String) async throws {
        guard let peer else { throw RemoteWorkspaceVoiceConnectionError.peerUnavailable }
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
        try Task.checkCancellation()
    }

    func setConversationAudio(_ enabled: Bool) {
        guard microphone != nil else { return }
        if enabled {
            microphone?.isEnabled = true
            RTCAudioSession.sharedInstance().isAudioEnabled = true
        } else {
            microphone?.isEnabled = false
            // Manual audio OFF stops and uninitializes both I/O directions and
            // balances WebRTC's activation. Muting the track alone doesn't do this.
            RTCAudioSession.sharedInstance().isAudioEnabled = false
        }
    }

    func close() {
        setConversationAudio(false)
        RTCAudioSession.sharedInstance().remove(self)
        onEvent = nil
        onAudioFailure = nil
        onMediaLost = nil
        peer?.delegate = nil
        events?.delegate = nil
        events?.close()
        peer?.close()
        events = nil
        microphone = nil
        peer = nil
    }
}

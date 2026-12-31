import Combine
import Foundation
import Network
import RepoPromptIrohTransport
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import UIKit

@MainActor
final class RemoteAppModel: ObservableObject {
    enum ConnectionState: Equatable {
        case unpaired
        case discovering
        case connected
        case disconnected
    }

    enum Authority: String, CaseIterable, Identifiable {
        case observe
        case respond
        case control
        case danger

        var id: String { rawValue }

        init(_ level: RemoteAuthorityLevel) {
            switch level {
            case .observe: self = .observe
            case .respond: self = .respond
            case .control: self = .control
            case .danger: self = .danger
            }
        }
    }

    enum TranscriptDetailState: Equatable {
        case loading
        case loaded
        case failed
    }

    struct ConnectionFactory {
        let prepare: (StoredRemotePairingAttempt, Data, UInt64, String, @MainActor () throws -> Void) async throws
            -> (StoredRemoteCredential, any RemoteConnectionCandidate)
        let open: (StoredRemoteCredential, Data, UInt64, inout RemoteReconnectDiagnostics.Attempt) async throws
            -> any RemoteConnectionCandidate

        static var live: Self {
            Self(
                prepare: { attempt, secret, generation, name, willSendLegacyHello in
                    try await RemoteIrohGatewayTransport.preparePairing(
                        attempt: attempt, identitySecret: secret, generation: generation, deviceName: name,
                        willSendLegacyHello: willSendLegacyHello
                    )
                },
                open: { stored, secret, generation, diagnostics in
                    try await RemoteIrohGatewayTransport.open(
                        stored: stored, identitySecret: secret, generation: generation, diagnostics: &diagnostics
                    )
                }
            )
        }
    }

    // MARK: - Scoped @Observable Stores

    let pairingCoordinator: RemotePairingCoordinator
    let connectionSupervisor: RemoteConnectionSupervisor
    let sessionStore: RemoteSessionStore
    let transcriptStore: RemoteTranscriptStore
    let commandDispatcher: RemoteCommandDispatcher
    let imageLoader: RemoteImageLoader
    let notificationManager: RemoteNotificationManager
    let composerDrafts = RemoteComposerDraftStore()
    let modelShortcuts: RemoteModelShortcuts

    init(
        credentialStore: any RemoteCredentialStoring = RemoteCredentialStore(),
        irohIdentityStore: RemoteIrohIdentityStore = RemoteIrohIdentityStore(),
        connectionFactory: ConnectionFactory = .live,
        monitorNetwork: Bool = true,
        modelShortcutDefaults: UserDefaults? = .standard,
        reconnectHistoryDefaults: UserDefaults? = .standard,
        notificationDefaults: UserDefaults? = .standard,
        notificationBridge: RemoteNotificationBridge? = nil
    ) {
        let pairing = RemotePairingCoordinator(
            credentialStore: credentialStore,
            irohIdentityStore: irohIdentityStore
        )
        let connection = RemoteConnectionSupervisor(
            pairingCoordinator: pairing,
            connectionFactory: connectionFactory,
            reconnectHistoryDefaults: reconnectHistoryDefaults
        )
        let sessions = RemoteSessionStore()
        let transcripts = RemoteTranscriptStore()
        let commands = RemoteCommandDispatcher()
        let images = RemoteImageLoader()
        let notifications = RemoteNotificationManager(
            defaults: notificationDefaults,
            bridge: notificationBridge ?? .shared
        )

        pairingCoordinator = pairing
        connectionSupervisor = connection
        sessionStore = sessions
        transcriptStore = transcripts
        commandDispatcher = commands
        imageLoader = images
        notificationManager = notifications
        modelShortcuts = RemoteModelShortcuts(defaults: modelShortcutDefaults)

        configureStoreWiring()

        if monitorNetwork {
            connectionSupervisor.startNetworkMonitoring()
        }
        // Restore pairing BEFORE attaching the notification bridge so buffered
        // cold-launch notification payloads have `storedCredential` ready for decryption.
        restorePairing()
        attachNotificationManager()
    }

    // MARK: - Compatibility Facade Properties

    var connectionState: ConnectionState { connectionSupervisor.connectionState }
    var authority: Authority { sessionStore.authority }
    var showingPairing: Bool {
        get { pairingCoordinator.showingPairing }
        set { pairingCoordinator.setShowingPairing(newValue) }
    }
    var transientError: String? { connectionSupervisor.transientError }
    var commandActivity: RemoteCommandActivityState { commandDispatcher.commandActivity }
    var lastCommandCompletion: RemoteCommandCompletion? { commandDispatcher.lastCommandCompletion }
    var lastAcceptedCommandID: UUID? { commandDispatcher.lastAcceptedCommandID }
    var lastAcceptedCommand: RemoteAcceptedCommand? { commandDispatcher.lastAcceptedCommand }
    var snapshot: RemoteSnapshot? { sessionStore.snapshot }
    var pendingWorkspacePresentation: RemoteWorkspacePresentation? { sessionStore.pendingWorkspacePresentation }
    var lastSyncAt: Date? { sessionStore.lastSyncAt }
    var workspaceHistory: [String: RemoteWorkspaceHistory] { sessionStore.workspaceHistory }
    var transcriptDetailStates: [UUID: TranscriptDetailState] { transcriptStore.transcriptDetailStates }
    var transcriptTimelinesBySessionID: [UUID: RemoteTranscriptTimelineState] { transcriptStore.transcriptTimelinesBySessionID }
    var unseenStateBySessionID: [UUID: RemoteSessionUnseenState] { sessionStore.unseenStateBySessionID }
    var provisionalSessionRoutes: [UUID: RemoteProvisionalSessionRoute] { sessionStore.provisionalSessionRoutes }
    var selectionOverridesBySessionID: [UUID: RemoteAgentSelection] { sessionStore.selectionOverridesBySessionID }
    var contextBuilderResult: RemoteContextBuilderResult? { commandDispatcher.contextBuilderResult }
    var diagnostics: RemoteDiagnostics? { connectionSupervisor.diagnostics }
    var notificationStatus: String { notificationManager.notificationStatus }
    var pendingSessionID: UUID? { notificationManager.pendingSessionID }
    var connectionIssue: String? { connectionSupervisor.connectionIssue }
    var pairingProgress: String? { pairingCoordinator.pairingProgress }
    var isRecovering: Bool { connectionSupervisor.isRecovering }
    var pairingStorageUnavailable: Bool { pairingCoordinator.pairingStorageUnavailable }
    var scannerGeneration: Int { pairingCoordinator.scannerGeneration }
    var networkStatus: String { connectionSupervisor.networkStatus }
    var reconnectHistory: [RemoteReconnectDiagnostics.Entry] { connectionSupervisor.reconnectHistory }
    var lastConnectionEvent: String { connectionSupervisor.lastConnectionEvent }
    var transportStatus: String { connectionSupervisor.transportStatus }
    var irohPathStatus: String { connectionSupervisor.irohPathStatus }
    var notificationRelayURL: String {
        get { notificationManager.notificationRelayURL }
        set { notificationManager.notificationRelayURL = newValue }
    }
    var isSettingsPresented: Bool {
        get { connectionSupervisor.isSettingsPresented }
        set { connectionSupervisor.isSettingsPresented = newValue }
    }

    var isPaired: Bool { pairingCoordinator.isPaired }
    var hasPendingPairing: Bool { pairingCoordinator.hasPendingPairing }
    var canCancelPendingPairing: Bool { pairingCoordinator.canCancelPendingPairing }
    var canResetPendingConfirmation: Bool { pairingCoordinator.canResetPendingConfirmation }
    var connectionStatusLabel: String { connectionSupervisor.connectionStatusLabel }
    var isCommandInFlight: Bool { commandDispatcher.isCommandInFlight }

    func isCommandInFlight(_ commandID: UUID?) -> Bool {
        commandDispatcher.isCommandInFlight(commandID)
    }

    var sessions: [SessionRow] { sessionStore.sessions }

    func session(id: UUID) -> SessionRow? {
        sessionStore.session(id: id)
    }

    func chatList(for workspaceID: String) -> [RemoteChatListItem] {
        sessionStore.chatList(for: workspaceID)
    }

    var transcriptItemsBySessionID: [UUID: [RemoteTranscriptItem]] {
        transcriptStore.transcriptItemsBySessionID
    }

    func transcriptItems(for sessionID: UUID) -> [RemoteTranscriptItem] {
        transcriptStore.transcriptItems(for: sessionID)
    }

    func transcriptItems(for sessionID: String) -> [RemoteTranscriptItem] {
        transcriptStore.transcriptItems(for: sessionID)
    }

    func presentationElements(for sessionID: UUID) -> [RemoteTranscriptPresentationElement] {
        transcriptStore.presentationElements(for: sessionID)
    }

    func navigationRows(
        for workspaceID: String,
        selectedSessionID: UUID?
    ) -> [RemoteSessionNavigationRow] {
        sessionStore.navigationRows(for: workspaceID, selectedSessionID: selectedSessionID)
    }

    func workspaceID(forPendingSessionID sessionID: UUID) -> String? {
        sessionStore.workspaceID(forPendingSessionID: sessionID)
    }

    func setVisibleSessionID(_ sessionID: UUID?) {
        sessionStore.setVisibleSessionID(sessionID)
        if let sessionID {
            transcriptStore.touch(sessionID: sessionID)
        }
    }

    func acknowledgeSession(_ sessionID: UUID) {
        sessionStore.acknowledgeSession(sessionID)
    }

    var workspaces: [RemoteWorkspaceSummary] { sessionStore.workspaces }
    var attentionItems: [RemoteAttentionItem] { sessionStore.attentionItems }
    var workflowCatalog: [RemoteWorkflowDescriptor] { sessionStore.workflowCatalog }
    var agentCatalog: [RemoteAgentDescriptor] { sessionStore.agentCatalog }
    var agentCatalogMetadata: RemoteCatalogMetadata? { sessionStore.agentCatalogMetadata }

    /// An interruption can pause sending without interrupting local editing.
    var canDraftChat: Bool { sessionStore.canDraftChat }

    var canControlChat: Bool {
        connectionState == .connected && canDraftChat
    }

    var canSendAttachments: Bool {
        agentCatalogMetadata?.supportsAttachments == true && canControlChat
    }

    // MARK: - Voice & Workspace Presentation

    func workspaceVoiceUnavailableReason(for workspaceID: UUID?) -> String? {
        guard connectionState == .connected else { return "Connect to the paired Mac to start voice." }
        guard let workspaceID else { return "Select a workspace to start voice." }
        guard workspaces.contains(where: { UUID(uuidString: $0.workspaceID) == workspaceID }) else {
            return "The selected workspace is unavailable on the Mac."
        }
        guard canControlChat else { return "Set Remote’s Default authority to Control on the Mac to start voice." }
        guard agentCatalogMetadata?.supportsWorkspaceVoice == true else {
            return "Workspace Voice requires a compatible RepoPrompt build on the Mac."
        }
        return nil
    }

    func workspaceVoice(_ request: RemoteWorkspaceVoiceRequest) async throws -> RemoteWorkspaceVoiceStatus {
        guard let gateway = connectionSupervisor.gateway else {
            throw RemoteWorkspaceVoiceConnectionError.macUnavailable
        }
        let response = try await gateway.workspaceVoice(request)
        guard response.callID == request.callID, response.workspaceID == request.workspaceID else {
            throw RemoteGatewayError.invalidResponse
        }
        return response
    }

    func setWorkspacePresentation(_ request: RemoteWorkspacePresentation) async throws {
        guard sessionStore.pendingWorkspacePresentation == nil else { return }
        guard canControlChat, let gateway = connectionSupervisor.gateway else {
            throw RemoteGatewayError.requestRejected(.init(
                code: "forbidden", message: "Connect to the Mac with Control permission to manage workspaces."
            ))
        }
        sessionStore.setPendingWorkspacePresentation(request)
        defer { sessionStore.setPendingWorkspacePresentation(nil) }
        let response = try await gateway.setWorkspacePresentation(request)
        guard response == request else { throw RemoteGatewayError.invalidResponse }
        guard connectionSupervisor.gateway === gateway else { throw CancellationError() }
        try await refreshSnapshot()
    }

    // MARK: - Pairing & Lifecycle

    func observeNetworkPath(_ status: NWPath.Status, interface: String) {
        connectionSupervisor.observeNetworkPath(status, interface: interface)
    }

    func beginPairing() {
        guard pairingCoordinator.beginPairing(onReset: { [weak self] in
            self?.connectionSupervisor.clearTransientError()
            self?.connectionSupervisor.setConnectionIssue(nil)
        }) else { return }
        connectionSupervisor.setConnectionState(.discovering)
    }

    func handleQRCode(_ value: String) {
        pairingCoordinator.handleQRCode(
            value,
            onPrepared: { [weak self] in
                self?.connectionSupervisor.clearTransientError()
                self?.retryConnection()
            },
            onError: { [weak self] message in
                self?.presentError(message)
            }
        )
    }

    func cancelPairing() {
        if pairingCoordinator.cancelPairing() {
            connectionSupervisor.setConnectionState(.unpaired)
        }
    }

    func cancelPendingPairing() {
        guard canCancelPendingPairing else { return }
        connectionSupervisor.stopConnection()
        clearLocalPairing(message: "Generate a new pairing code on your Mac, then scan it here.")
    }

    func resetPendingConfirmation() {
        guard canResetPendingConfirmation else { return }
        connectionSupervisor.stopConnection()
        clearLocalPairing(message: "Check Remote settings on your Mac. Cancel a pending attempt or unpair this device there, then generate a new code.")
    }

    func resetPairingStorage() {
        guard pairingStorageUnavailable else { return }
        connectionSupervisor.stopConnection()
        clearLocalPairing(message: "Check Remote settings on your Mac. Unpair it there if it still appears, then generate a new code.")
    }

    func retryConnection() {
        connectionSupervisor.retryConnection(restorePairing: { [weak self] in
            self?.restorePairing()
        })
    }

    private var phoneSceneActive = false
    private var carPlaySceneActive = false

    func setSceneActive(_ active: Bool) {
        phoneSceneActive = active
        connectionSupervisor.setSceneActive(phoneSceneActive || carPlaySceneActive)
    }

    func setCarPlaySceneActive(_ active: Bool) {
        carPlaySceneActive = active
        connectionSupervisor.setSceneActive(phoneSceneActive || carPlaySceneActive)
    }

    func setVoiceConnectionNeeded(_ needed: Bool) {
        connectionSupervisor.setVoiceConnectionNeeded(needed)
    }

    func disconnect() {
        connectionSupervisor.disconnect()
    }

    func unpair() {
        guard pairingCoordinator.storedCredential != nil else { return }
        let preferredGateway = connectionSupervisor.detachGateway()
        connectionSupervisor.pauseAndStopForUnpair()

        pairingCoordinator.startUnpair(
            preferredGateway: preferredGateway,
            nextIrohGeneration: { [weak self] in
                self?.connectionSupervisor.nextIrohGeneration() ?? 0
            },
            onLocalCleanupSucceeded: { [weak self] in
                self?.resetAllStoresAfterLocalUnpair(message: "Removing pairing from the Mac…")
            },
            onLocalCleanupFailed: { [weak self] message in
                self?.connectionSupervisor.pauseForKeychainFailure(message)
            },
            onOutcome: { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .revoked, .alreadyRevoked:
                    self.connectionSupervisor.setConnectionIssue(nil)
                case .cancelled:
                    if self.connectionSupervisor.connectionIssue == "Removing pairing from the Mac…" {
                        self.connectionSupervisor.setConnectionIssue(nil)
                    }
                case .noTransport, .failed, .timedOut:
                    self.connectionSupervisor.setConnectionIssue(
                        "Pairing was removed from this device. If the Mac still lists it, unpair it in Mac Settings before pairing again."
                    )
                }
            }
        )
    }

    // MARK: - Commands

    @discardableResult
    func startRun(
        in workspaceID: String,
        message: String,
        workflowID: String? = nil,
        agentID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        interviewFirst: Bool = false,
        attachments: [RemoteDraftAttachment] = []
    ) -> UUID {
        let request = RemoteCommandRequest(
            operation: .startRun,
            workspaceID: workspaceID,
            message: message,
            agentID: agentID?.isEmpty == true ? nil : agentID,
            modelID: modelID?.isEmpty == true ? nil : modelID,
            reasoningEffort: reasoningEffort?.isEmpty == true ? nil : reasoningEffort,
            workflowID: workflowID?.isEmpty == true ? nil : workflowID,
            interviewFirst: interviewFirst ? true : nil,
            attachmentIDs: attachments.isEmpty ? nil : attachments.map(\.id)
        )
        return commandDispatcher.sendCommand(request, attachments: attachments)
    }

    @discardableResult
    func configureTool(
        workspaceID: String,
        sessionID: UUID? = nil,
        settingID: String,
        enabled: Bool,
        expectedRevision: Int
    ) -> UUID {
        commandDispatcher.sendCommand(RemoteCommandRequest(
            operation: .configureTools,
            workspaceID: workspaceID,
            sessionID: sessionID,
            toolMutation: RemoteToolMutation(
                settingID: settingID,
                enabled: enabled,
                expectedRevision: expectedRevision
            )
        ))
    }

    @discardableResult
    func configureSession(
        sessionID: UUID,
        workspaceID: String,
        agentID: String? = nil,
        modelID: String? = nil,
        reasoningEffort: String? = nil
    ) -> UUID {
        commandDispatcher.sendCommand(RemoteCommandRequest(
            operation: .configureSession,
            workspaceID: workspaceID,
            sessionID: sessionID,
            agentID: agentID,
            modelID: modelID,
            reasoningEffort: reasoningEffort
        ))
    }

    @discardableResult
    func continueChat(
        sessionID: UUID,
        workspaceID: String,
        message: String,
        runState: RemoteRunState? = nil,
        attachments: [RemoteDraftAttachment] = []
    ) -> UUID {
        let authoritativeSession = sessionStore.snapshot?.sessions.first { $0.sessionID == sessionID }
        let state = authoritativeSession?.runState
            ?? runState
            ?? sessionStore.provisionalSessionRoutes[sessionID]?.runState
            ?? .idle
        let policy = RemoteComposerPolicy.resolve(
            runState: state,
            pendingInteraction: authoritativeSession?.pendingInteraction
        )
        guard let operation = policy.primaryOperation, attachments.isEmpty || policy.canAttach else {
            let commandID = UUID()
            commandDispatcher.recordCommandCompletion(.init(commandID: commandID, operation: .followUp, outcome: .rejected))
            presentError(attachments.isEmpty
                ? "Respond to the pending interaction before sending another message."
                : "Wait for the current run to finish before sending attachments.")
            return commandID
        }
        return commandDispatcher.sendCommand(RemoteCommandRequest(
            operation: operation,
            workspaceID: workspaceID,
            sessionID: sessionID,
            message: message,
            attachmentIDs: attachments.isEmpty ? nil : attachments.map(\.id)
        ), attachments: attachments)
    }

    func followUp(sessionID: UUID, workspaceID: String, message: String) {
        commandDispatcher.sendCommand(
            RemoteCommandRequest(
                operation: .followUp,
                workspaceID: workspaceID,
                sessionID: sessionID,
                message: message
            )
        )
    }

    func resume(sessionID: UUID, workspaceID: String, message: String) {
        commandDispatcher.sendCommand(
            RemoteCommandRequest(
                operation: .resume,
                workspaceID: workspaceID,
                sessionID: sessionID,
                message: message
            )
        )
    }

    func runContextBuilder(
        in workspaceID: String,
        instructions: String,
        responseType: String
    ) {
        commandDispatcher.sendCommand(
            RemoteCommandRequest(
                operation: .contextBuilder,
                workspaceID: workspaceID,
                message: instructions,
                contextBuilderResponseType: responseType == "clarify" ? nil : responseType
            )
        )
    }

    func steer(sessionID: UUID, workspaceID: String, message: String) {
        commandDispatcher.sendCommand(
            RemoteCommandRequest(
                operation: .steer,
                workspaceID: workspaceID,
                sessionID: sessionID,
                message: message
            )
        )
    }

    @discardableResult
    func cancel(sessionID: UUID, workspaceID: String) -> UUID {
        commandDispatcher.sendCommand(
            RemoteCommandRequest(
                operation: .cancel,
                workspaceID: workspaceID,
                sessionID: sessionID
            )
        )
    }

    @discardableResult
    func respond(
        sessionID: UUID,
        workspaceID: String,
        interactionID: UUID,
        decision: String? = nil,
        message: String? = nil,
        answers: [String: [String]] = [:],
        secret: String? = nil,
        questionAnswers: [String: RemoteQuestionAnswer]? = nil
    ) -> UUID {
        commandDispatcher.sendCommand(
            RemoteCommandRequest(
                operation: .respond,
                workspaceID: workspaceID,
                sessionID: sessionID,
                interactionID: interactionID,
                message: message,
                decision: decision,
                answers: answers,
                secret: secret,
                questionAnswers: questionAnswers
            )
        )
    }

    // MARK: - Notifications & Diagnostics

    func enableNotifications() {
        notificationManager.enableNotifications()
    }

    func refreshDiagnostics() {
        connectionSupervisor.refreshDiagnostics()
    }

    func refreshDiagnosticsIfSettingsOpen() {
        connectionSupervisor.refreshDiagnosticsIfSettingsOpen()
    }

    func consumePendingSessionID() -> UUID? {
        notificationManager.consumePendingSessionID()
    }

    // MARK: - State & History Refresh

    func refreshRemoteState() {
        connectionSupervisor.clearTransientError()
        guard connectionSupervisor.gateway != nil else { retryConnection(); return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await refreshSnapshot()
                refreshChatList()
            } catch {
                guard !RemoteErrorClassification.isExpectedCancellation(error) else { return }
                presentError(error.localizedDescription)
            }
        }
    }

    func selectHistoryWorkspace(_ workspaceID: String?) {
        sessionStore.selectHistoryWorkspace(
            workspaceID,
            gateway: connectionSupervisor.gateway,
            onReconnectNeeded: { [weak self] in self?.connectionSupervisor.startConnectionRecovery() }
        )
    }

    func retryChatList() {
        guard connectionSupervisor.gateway != nil else { retryConnection(); return }
        refreshChatList()
    }

    func refreshChatList() {
        sessionStore.refreshChatList(
            using: connectionSupervisor.gateway,
            onReconnectNeeded: { [weak self] in self?.connectionSupervisor.startConnectionRecovery() }
        )
    }

    func loadMoreChatList() {
        sessionStore.loadMoreChatList(
            using: connectionSupervisor.gateway,
            onReconnectNeeded: { [weak self] in self?.connectionSupervisor.startConnectionRecovery() }
        )
    }

    // MARK: - Transcript & Images

    func retryTranscript(for sessionID: UUID) {
        guard connectionSupervisor.gateway != nil else { retryConnection(); return }
        loadTranscript(for: sessionID)
    }

    func loadTranscript(for sessionID: UUID) {
        transcriptStore.loadTranscript(
            for: sessionID,
            gateway: connectionSupervisor.gateway,
            visibleSessionID: sessionStore.visibleSessionID,
            onAcknowledge: { [weak self] in self?.sessionStore.acknowledgeSession($0) },
            onReconnectNeeded: { [weak self] in self?.connectionSupervisor.startConnectionRecovery() },
            onError: { [weak self] in self?.presentError($0) }
        )
    }

    func loadMoreTranscript(for sessionID: UUID) {
        transcriptStore.loadMoreTranscript(
            for: sessionID,
            gateway: connectionSupervisor.gateway,
            visibleSessionID: sessionStore.visibleSessionID,
            onError: { [weak self] in self?.presentError($0) }
        )
    }

    func loadTranscriptDetails(for sessionID: UUID, itemID: UUID) {
        transcriptStore.loadTranscriptDetails(
            for: sessionID,
            itemID: itemID,
            gateway: connectionSupervisor.gateway,
            onClearTransientError: { [weak self] in self?.connectionSupervisor.clearTransientError() }
        )
    }

    func transcriptHasMore(for sessionID: UUID) -> Bool {
        transcriptStore.transcriptHasMore(for: sessionID)
    }

    func imageThumbnail(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> Data {
        try await imageLoader.imageThumbnail(sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
    }

    func thumbnailImage(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> UIImage {
        try await imageLoader.thumbnailImage(sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
    }

    func originalImage(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> Data {
        try await imageLoader.originalImage(sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
    }

    func originalUIImage(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> UIImage {
        try await imageLoader.originalUIImage(sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
    }

    func presentError(_ message: String) {
        connectionSupervisor.presentError(message)
    }

    // MARK: - Internal Snapshot Sync

    func refreshSnapshot(forceReplace: Bool = false) async throws {
        guard let client = connectionSupervisor.gateway else { throw RemotePairingError.unavailableDesktop }
        let newSnapshot = try await client.snapshot()
        try Task.checkCancellation()
        guard connectionSupervisor.gateway === client else { throw CancellationError() }
        guard newSnapshot.desktop.instanceID == pairingCoordinator.storedCredential?.desktopInstanceID else {
            throw RemoteIrohTransportError.serverEndpointMismatch
        }
        guard sessionStore.shouldAcceptSnapshot(newSnapshot, forceReplace: forceReplace) else {
            return
        }
        applySnapshot(newSnapshot)
    }

    // MARK: - Private Wiring

    private func configureStoreWiring() {
        connectionSupervisor.configure(callbacks: .init(
            onConnected: { [weak self] _, firstSnapshot in
                guard let self else { return }
                self.applySnapshot(firstSnapshot)
                self.refreshChatList()
                if let visibleSessionID = self.sessionStore.visibleSessionID {
                    self.loadTranscript(for: visibleSessionID)
                }
                self.notificationManager.registerPendingNotificationIfPossible()
            },
            onDisconnected: { [weak self] in
                guard let self else { return }
                self.transcriptStore.cancelAllTasks()
                let provisionalIDs = self.sessionStore.handleDisconnect()
                self.notificationManager.clearPendingSessionIfContained(in: provisionalIDs)
            },
            onEvent: { [weak self] event in
                guard let self else { return .snapshotRequired }
                let (result, effects) = self.sessionStore.applyEvent(
                    event,
                    knownTranscriptRevisions: self.transcriptStore.knownTranscriptRevisions
                )
                if let effects {
                    self.applyReconciliationEffects(effects)
                }
                return result
            },
            onAppliedEvent: { [weak self] event in
                self?.handleAppliedEvent(event)
            },
            onSnapshotRequired: { [weak self] in
                guard let self else { return }
                try await self.refreshSnapshot(forceReplace: true)
                if let visibleSessionID = self.sessionStore.visibleSessionID {
                    self.loadTranscript(for: visibleSessionID)
                }
            },
            onRequiresNewPairing: { [weak self] message in
                self?.clearLocalPairing(message: message)
            },
            onDiagnosticsUpdated: { [weak self] diagnostics in
                self?.notificationManager.updateStatusFromDiagnostics(diagnostics)
            },
            onTransientError: { [weak self] message in
                self?.connectionSupervisor.presentError(message)
            },
            onClearTransientError: { [weak self] in
                self?.connectionSupervisor.clearTransientError()
            },
            currentCursor: { [weak self] in
                self?.sessionStore.reducerCursor ?? 0
            }
        ))

        commandDispatcher.configure(environment: .init(
            currentGateway: { [weak self] in self?.connectionSupervisor.gateway },
            supportsAttachments: { [weak self] in self?.agentCatalogMetadata?.supportsAttachments == true },
            currentSessionRevision: { [weak self] sessionID in
                self?.sessionStore.snapshot?.sessions.first(where: { $0.sessionID == sessionID })?.transcriptRevision
            },
            currentPendingInteractionID: { [weak self] sessionID in
                self?.sessionStore.snapshot?.sessions.first(where: { $0.sessionID == sessionID })?.pendingInteraction?.id
            },
            refreshSnapshot: { [weak self] in
                guard let self else { return }
                try await self.refreshSnapshot()
            },
            refreshChatList: { [weak self] in
                self?.refreshChatList()
            },
            refreshLatestTranscript: { [weak self] sessionID, revision in
                guard let self else { return }
                self.transcriptStore.refreshLatestTranscript(
                    for: sessionID,
                    revision: revision,
                    gateway: self.connectionSupervisor.gateway,
                    visibleSessionID: self.sessionStore.visibleSessionID,
                    onError: { [weak self] in self?.presentError($0) }
                )
            },
            refreshDiagnosticsIfSettingsOpen: { [weak self] in
                self?.connectionSupervisor.refreshDiagnosticsIfSettingsOpen()
            },
            recordSelectionOverride: { [weak self] selection, sessionID in
                self?.sessionStore.setSelectionOverride(selection, for: sessionID)
            },
            rememberModelShortcut: { [weak self] choice in
                self?.modelShortcuts.remember(choice)
            },
            recordProvisionalRoute: { [weak self] route in
                self?.sessionStore.addProvisionalRoute(route)
                self?.notificationManager.setPendingSessionID(route.sessionID)
            },
            recordNotificationsRegistered: { [weak self] relayConfigured in
                self?.notificationManager.recordRegistrationAccepted(relayURLConfigured: relayConfigured)
            },
            recordDraftCompletion: { [weak self] completion in
                self?.composerDrafts.record(completion)
            },
            presentError: { [weak self] message in
                self?.connectionSupervisor.presentError(message)
            },
            clearTransientError: { [weak self] in
                self?.connectionSupervisor.clearTransientError()
            }
        ))

        imageLoader.configure(
            currentGateway: { [weak self] in self?.connectionSupervisor.gateway },
            currentDesktopInstanceID: { [weak self] in self?.sessionStore.snapshot?.desktop.instanceID }
        )
    }

    private func attachNotificationManager() {
        notificationManager.attach(callbacks: .init(
            storedCredential: { [weak self] in self?.pairingCoordinator.storedCredential },
            isConnected: { [weak self] in self?.connectionSupervisor.connectionState == .connected },
            hasGateway: { [weak self] in self?.connectionSupervisor.gateway != nil },
            registerDeviceToken: { [weak self] registration in
                self?.commandDispatcher.sendCommand(
                    RemoteCommandRequest(
                        operation: .registerNotifications,
                        notificationRegistration: registration
                    )
                )
            },
            refreshDiagnosticsIfSettingsOpen: { [weak self] in
                self?.connectionSupervisor.refreshDiagnosticsIfSettingsOpen()
            },
            startConnectionRecovery: { [weak self] in
                self?.connectionSupervisor.startConnectionRecovery()
            },
            presentError: { [weak self] message in
                self?.connectionSupervisor.presentError(message)
            }
        ))
    }

    private func restorePairing() {
        let result = pairingCoordinator.restorePairing()
        connectionSupervisor.applyRestoredPairing(result)
    }

    private func clearLocalPairing(message: String) {
        guard pairingCoordinator.deleteLocalKeychainPairing() else {
            connectionSupervisor.pauseForKeychainFailure(
                "The device could not remove pairing from Keychain. Unlock the device and try again."
            )
            return
        }
        resetAllStoresAfterLocalUnpair(message: message)
    }

    private func resetAllStoresAfterLocalUnpair(message: String) {
        sessionStore.reset()
        transcriptStore.reset()
        commandDispatcher.reset()
        imageLoader.clearCache()
        notificationManager.reset()
        composerDrafts.removeAll()
        modelShortcuts.clear()
        connectionSupervisor.resetAfterLocalUnpair(message: message)
    }

    private func applySnapshot(_ newSnapshot: RemoteSnapshot) {
        let effects = sessionStore.applySnapshot(
            newSnapshot,
            knownTranscriptRevisions: transcriptStore.knownTranscriptRevisions
        )
        applyReconciliationEffects(effects)
    }

    private func applyReconciliationEffects(_ effects: RemoteSessionStore.SnapshotReconciliationEffects) {
        if effects.isRevisionEpochReset {
            transcriptStore.resetRevisionEpochs()
        }
        for update in effects.revisionUpdates {
            if update.shouldTriggerHandle {
                handleTranscriptRevision(sessionID: update.sessionID, revision: update.revision)
            } else {
                transcriptStore.recordKnownRevision(update.revision, for: update.sessionID)
            }
        }
        transcriptStore.pruneKnownRevisions(keeping: effects.currentSessionIDs)
        if let (visibleID, revision) = effects.visibleSessionRevisionOnEpochReset {
            transcriptStore.refreshLatestTranscript(
                for: visibleID,
                revision: revision,
                gateway: connectionSupervisor.gateway,
                visibleSessionID: sessionStore.visibleSessionID,
                onError: { [weak self] in self?.presentError($0) }
            )
        }
    }

    private func handleAppliedEvent(_ event: RemoteEvent) {
        guard event.type == .transcriptItemsAppended,
              let sessionID = event.sessionID,
              case let .text(revisionText) = event.payload,
              let revision = UInt64(revisionText)
        else {
            return
        }
        handleTranscriptRevision(sessionID: sessionID, revision: revision)
    }

    private func handleTranscriptRevision(sessionID: UUID, revision: UInt64) {
        transcriptStore.handleTranscriptRevision(
            sessionID: sessionID,
            revision: revision,
            isVisible: sessionStore.visibleSessionID == sessionID,
            gateway: connectionSupervisor.gateway,
            visibleSessionID: sessionStore.visibleSessionID,
            onAcknowledge: { [weak self] in self?.sessionStore.acknowledgeSession($0) },
            onMarkUnread: { [weak self] in self?.sessionStore.markNarrativeUnread(for: $0) },
            onError: { [weak self] in self?.presentError($0) }
        )
    }
}

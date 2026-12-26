import Foundation
import Network
import Observation
import OSLog
import RepoPromptIrohTransport
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import UIKit

enum RemoteErrorClassification {
    static func isExpectedCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}

@MainActor @Observable
final class RemoteConnectionSupervisor {
    struct Callbacks {
        let onConnected: @MainActor (any RemoteGatewayTransport, RemoteSnapshot) -> Void
        let onDisconnected: @MainActor () -> Void
        let onEvent: @MainActor (RemoteEvent) -> RemoteSnapshotApplyResult
        let onAppliedEvent: @MainActor (RemoteEvent) -> Void
        let onSnapshotRequired: @MainActor () async throws -> Void
        let onRequiresNewPairing: @MainActor (String) -> Void
        let onDiagnosticsUpdated: @MainActor (RemoteDiagnostics) -> Void
        let onTransientError: @MainActor (String) -> Void
        let onClearTransientError: @MainActor () -> Void
        let currentCursor: @MainActor () -> UInt64
    }

    private enum ObservedPath: Equatable {
        case usable(RemoteReconnectDiagnostics.Network)
        case requiresConnection
        case offline
    }

    private(set) var connectionState: RemoteAppModel.ConnectionState = .unpaired
    private(set) var connectionIssue: String?
    private(set) var isRecovering = false
    private(set) var networkStatus: String = "Unknown"
    private(set) var reconnectHistory: [RemoteReconnectDiagnostics.Entry]
    private(set) var lastConnectionEvent: String = "Not connected"
    private(set) var transportStatus: String = "None"
    private(set) var irohPathStatus: String = "Unknown"
    private(set) var diagnostics: RemoteDiagnostics?
    private(set) var transientError: String?

    var isSettingsPresented = false

    @ObservationIgnored private(set) var gateway: (any RemoteGatewayTransport)?
    @ObservationIgnored private let pairingCoordinator: RemotePairingCoordinator
    @ObservationIgnored private let connectionFactory: RemoteAppModel.ConnectionFactory
    @ObservationIgnored private let reconnectHistoryDefaults: UserDefaults?
    @ObservationIgnored private var callbacks: Callbacks?

    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var transientErrorTask: Task<Void, Never>?
    @ObservationIgnored private var transientErrorID = UUID()
    @ObservationIgnored private var activeConnectionAttemptID: UUID?
    @ObservationIgnored private var authenticatedConnectionAttemptID: UUID?
    @ObservationIgnored private var isSleepingForBackoff = false
    @ObservationIgnored private var irohGeneration: UInt64 = 0
    @ObservationIgnored private var isSceneActive = true
    @ObservationIgnored private var voiceConnectionNeeded = false
    @ObservationIgnored private var networkMonitor: RemoteNetworkMonitor?
    @ObservationIgnored private var appliedNetworkPath: ObservedPath?
    @ObservationIgnored private var pendingNetworkPath: ObservedPath?
    @ObservationIgnored private var networkPathTask: Task<Void, Never>?
    @ObservationIgnored private var networkAvailable = true
    @ObservationIgnored private var reconnectBackoff = RemoteConnectionBackoff()
    @ObservationIgnored private var reconnectNetwork = RemoteReconnectDiagnostics.Network.unknown
    @ObservationIgnored private var reconnectNetworkRevision = 0
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private var recoveryStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var reconnectLogSentAt: [RemoteReconnectDiagnostics.Outcome: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var automaticRecoveryPaused = false

    @ObservationIgnored private static let connectionLogger = Logger(subsystem: "com.repoprompt.remote", category: "Connection")

    init(
        pairingCoordinator: RemotePairingCoordinator,
        connectionFactory: RemoteAppModel.ConnectionFactory = .live,
        reconnectHistoryDefaults: UserDefaults? = .standard
    ) {
        self.pairingCoordinator = pairingCoordinator
        self.connectionFactory = connectionFactory
        self.reconnectHistoryDefaults = reconnectHistoryDefaults
        let historyData = reconnectHistoryDefaults?.data(forKey: RemoteReconnectDiagnostics.historyKey) ?? Data()
        let history = (try? JSONDecoder().decode([RemoteReconnectDiagnostics.Entry].self, from: historyData)) ?? []
        reconnectHistory = Array(history.suffix(RemoteReconnectDiagnostics.historyLimit))
    }

    deinit {
        connectionTask?.cancel()
        diagnosticsTask?.cancel()
        networkMonitor?.stop()
        networkPathTask?.cancel()
        transientErrorTask?.cancel()
    }

    func configure(callbacks: Callbacks) {
        self.callbacks = callbacks
    }

    var shouldMaintainConnection: Bool { isSceneActive || voiceConnectionNeeded }

    var connectionStatusLabel: String {
        if connectionState == .connected { return "Connected" }
        return isRecovering ? "Reconnecting…" : "Offline"
    }

    func nextIrohGeneration() -> UInt64 {
        irohGeneration &+= 1
        return irohGeneration
    }

    func startNetworkMonitoring() {
        networkMonitor = RemoteNetworkMonitor { [weak self] status, interface in
            self?.observeNetworkPath(status, interface: interface)
        }
        networkMonitor?.start()
    }

    func observeNetworkPath(_ status: NWPath.Status, interface: String) {
        let path: ObservedPath
        switch status {
        case .satisfied: path = .usable(.init(interface: interface))
        case .unsatisfied: path = .offline
        case .requiresConnection: path = .requiresConnection
        @unknown default: return
        }
        guard path != pendingNetworkPath else { return }
        networkPathTask?.cancel()
        networkPathTask = nil
        pendingNetworkPath = nil
        guard path != appliedNetworkPath else { return }
        if appliedNetworkPath == nil {
            applyNetworkPath(path)
            return
        }

        pendingNetworkPath = path
        let preserveConnection = connectionState == .connected || authenticatedConnectionAttemptID != nil
        let delay: Duration = path == .offline && preserveConnection ? .seconds(2) : .milliseconds(450)
        networkPathTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch { return }
            guard let self, pendingNetworkPath == path, !Task.isCancelled else { return }
            pendingNetworkPath = nil
            networkPathTask = nil
            applyNetworkPath(path)
        }
    }

    private func applyNetworkPath(_ path: ObservedPath) {
        let previousPath = appliedNetworkPath
        appliedNetworkPath = path
        reconnectNetworkRevision += 1
        switch path {
        case let .usable(network):
            reconnectNetwork = network
            networkAvailable = true
            setNetworkStatus("Online (\(network.rawValue))")
            if previousPath != nil {
                // Reset backoff when switching onto a usable network so recovery starts immediately.
                reconnectBackoff = RemoteConnectionBackoff()
                // Let Iroh migrate an authenticated connection even during first sync.
                if connectionState != .connected, authenticatedConnectionAttemptID == nil {
                    stopConnection()
                }
            } else if isSleepingForBackoff {
                reconnectBackoff = RemoteConnectionBackoff()
                connectionTask?.cancel()
            }
            startConnectionRecovery()
        case .offline:
            reconnectNetwork = .offline
            networkAvailable = false
            setNetworkStatus("Offline")
            stopConnection()
            if pairingCoordinator.pairingRecord != nil {
                setConnectionIssue("Network unavailable. Retrying when the device is back online.")
                setLastConnectionEvent("Network unavailable")
            }
        case .requiresConnection:
            reconnectNetwork = .unknown
            networkAvailable = true
            setNetworkStatus("Connection required")
            startConnectionRecovery()
        }
    }

    func setSceneActive(_ active: Bool) {
        let wasMaintaining = shouldMaintainConnection
        isSceneActive = active
        updateConnectionDemand(previouslyMaintaining: wasMaintaining)
    }

    func setVoiceConnectionNeeded(_ needed: Bool) {
        let wasMaintaining = shouldMaintainConnection
        voiceConnectionNeeded = needed
        updateConnectionDemand(previouslyMaintaining: wasMaintaining)
    }

    private func updateConnectionDemand(previouslyMaintaining: Bool) {
        guard previouslyMaintaining != shouldMaintainConnection else { return }
        if shouldMaintainConnection {
            startConnectionRecovery()
        } else {
            // A cancelled dial shouldn't delay foreground recovery. Preserve
            // the retry timer if a real failure already put us into backoff.
            if isRecovering && !isSleepingForBackoff {
                reconnectBackoff = RemoteConnectionBackoff()
            }
            stopConnection()
        }
    }

    func setConnectionState(_ next: RemoteAppModel.ConnectionState) {
        if connectionState != next { connectionState = next }
    }

    func setConnectionIssue(_ next: String?) {
        if connectionIssue != next { connectionIssue = next }
    }

    func setLastConnectionEvent(_ next: String) {
        if lastConnectionEvent != next { lastConnectionEvent = next }
    }

    private func setIsRecovering(_ next: Bool) {
        if isRecovering != next { isRecovering = next }
    }

    private func setNetworkStatus(_ next: String) {
        if networkStatus != next { networkStatus = next }
    }

    private func setTransportStatus(_ next: String) {
        if transportStatus != next { transportStatus = next }
    }

    private func setIrohPathStatus(_ next: String) {
        if irohPathStatus != next { irohPathStatus = next }
    }

    func setDiagnostics(_ next: RemoteDiagnostics?) {
        if diagnostics != next { diagnostics = next }
    }

    func presentError(_ message: String) {
        transientErrorTask?.cancel()
        transientErrorID = UUID()
        let errorID = transientErrorID
        if transientError != message { transientError = message }
        transientErrorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, self.transientErrorID == errorID else { return }
            if self.transientError != nil { self.transientError = nil }
        }
    }

    func clearTransientError() {
        transientErrorTask?.cancel()
        transientErrorTask = nil
        transientErrorID = UUID()
        if transientError != nil { transientError = nil }
    }

    func applyRestoredPairing(_ result: Result<StoredRemotePairing?, Error>) {
        switch result {
        case .success:
            setConnectionIssue(nil)
            setConnectionState(
                pairingCoordinator.isPaired ? .disconnected : (pairingCoordinator.hasPendingPairing ? .discovering : .unpaired)
            )
            startConnectionRecovery()
        case let .failure(error):
            setConnectionIssue(error.localizedDescription)
        }
    }

    func retryConnection(restorePairing: () -> Void) {
        guard !pairingCoordinator.isUnpairing else { return }
        automaticRecoveryPaused = false
        if pairingCoordinator.pairingStorageUnavailable {
            restorePairing()
            return
        }
        guard connectionState != .connected else { return }
        guard networkAvailable else {
            setConnectionIssue("Network unavailable. Retrying when the device is back online.")
            return
        }
        // Reset backoff so manual Reconnect / Retry Pairing runs immediately.
        reconnectBackoff = RemoteConnectionBackoff()
        if connectionTask != nil {
            if isSleepingForBackoff {
                connectionTask?.cancel()
            }
            return
        }
        startConnectionRecovery()
    }

    func disconnect() {
        automaticRecoveryPaused = true
        stopConnection()
        if pairingCoordinator.isPaired {
            setConnectionIssue("Disconnected. Tap Reconnect when you’re ready.")
        }
    }

    func pauseForKeychainFailure(_ message: String) {
        automaticRecoveryPaused = true
        setConnectionIssue(message)
    }

    func detachGateway() -> (any RemoteGatewayTransport)? {
        let current = gateway
        gateway = nil
        return current
    }

    func pauseAndStopForUnpair() {
        automaticRecoveryPaused = true
        stopConnection()
    }

    func resetAfterLocalUnpair(message: String) {
        recoveryStartedAt = nil
        reconnectAttempt = 0
        reconnectBackoff = RemoteConnectionBackoff()
        automaticRecoveryPaused = false
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        setDiagnostics(nil)
        setTransportStatus("None")
        setIrohPathStatus("Unknown")
        setLastConnectionEvent("Unpaired")
        setConnectionIssue(message)
        setConnectionState(.unpaired)
        clearTransientError()
    }

    func stopConnection() {
        // The cancelled supervisor owns the slot until its in-flight transport has unwound.
        connectionTask?.cancel()
        setIsRecovering(false)
        pairingCoordinator.setPairingProgress(nil)
        endConnectionCycle()
        if pairingCoordinator.pairingRecord != nil {
            setConnectionState(pairingCoordinator.isPaired ? .disconnected : .discovering)
        }
    }

    func startConnectionRecovery() {
        guard connectionTask == nil, shouldMaintainConnection, networkAvailable,
              pairingCoordinator.pairingRecord != nil, !pairingCoordinator.isUnpairing,
              !automaticRecoveryPaused, !pairingCoordinator.pairingStorageUnavailable
        else { return }
        let generation = UUID()
        activeConnectionAttemptID = generation
        setIsRecovering(true)
        connectionTask = Task { [weak self] in
            await self?.superviseConnection(generation: generation)
        }
    }

    func refreshDiagnosticsIfSettingsOpen() {
        guard isSettingsPresented else { return }
        refreshDiagnostics()
    }

    func refreshDiagnostics() {
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let gateway else { return }
                let result = try await gateway.diagnostics()
                guard !Task.isCancelled, self.gateway === gateway else { return }
                setDiagnostics(result)
                callbacks?.onDiagnosticsUpdated(result)
            } catch {
                guard !RemoteErrorClassification.isExpectedCancellation(error) else { return }
                callbacks?.onTransientError("Diagnostics unavailable: \(error.localizedDescription)")
            }
        }
    }

    private func endConnectionCycle() {
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        gateway?.close()
        gateway = nil
        setTransportStatus("None")
        setIrohPathStatus("Unknown")
        callbacks?.onDisconnected()
    }

    private func checkConnectionGeneration(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard activeConnectionAttemptID == generation, shouldMaintainConnection, networkAvailable else {
            throw CancellationError()
        }
    }

    private func superviseConnection(generation: UUID) async {
        defer {
            if activeConnectionAttemptID == generation {
                activeConnectionAttemptID = nil
                authenticatedConnectionAttemptID = nil
                connectionTask = nil
                isSleepingForBackoff = false
                setIsRecovering(false)
                pairingCoordinator.setPairingProgress(nil)
                if Task.isCancelled { startConnectionRecovery() }
            }
        }

        while !Task.isCancelled {
            do {
                if let deadline = reconnectBackoff.nextAttempt, deadline > .now {
                    isSleepingForBackoff = true
                    defer { isSleepingForBackoff = false }
                    try await ContinuousClock().sleep(until: deadline)
                }
                try checkConnectionGeneration(generation)
                guard let pairingRecord = pairingCoordinator.pairingRecord else { return }
                reconnectBackoff.started(at: .now)
                let (transport, firstSnapshot) = try await establishConnection(pairingRecord, generation: generation)
                guard (try? checkConnectionGeneration(generation)) != nil else {
                    transport.close()
                    return
                }
                gateway = transport
                reconnectBackoff.connected()
                setIsRecovering(false)
                pairingCoordinator.setPairingProgress(nil)
                setConnectionIssue(nil)
                setConnectionState(.connected)
                setTransportStatus("Iroh")
                setIrohPathStatus(transport.irohPath?.rawValue ?? "unknown")
                setLastConnectionEvent("Connected to Mac with Iroh")
                callbacks?.onClearTransientError()
                callbacks?.onConnected(transport, firstSnapshot)
                refreshDiagnosticsIfSettingsOpen()
                try await consumeEvents(using: transport, generation: generation)
            } catch {
                guard (try? checkConnectionGeneration(generation)) != nil else {
                    // Never penalize backoff when a dial or sleep was cancelled due to a
                    // benign transition (network switch, backgrounding, disconnect, or retry).
                    return
                }
                authenticatedConnectionAttemptID = nil
                endConnectionCycle()
                pairingCoordinator.setPairingProgress(nil)
                setConnectionState(pairingCoordinator.isPaired ? .disconnected : .discovering)

                let pairingError = if case let .preparing(attempt) = pairingCoordinator.pairingRecord,
                                      attempt.legacyHelloMayHaveBeenSent == true,
                                      !(error is RemoteCredentialStoreError)
                {
                    RemoteIrohTransportError.legacyPairingOutcomeUnknown as Error
                } else {
                    error
                }
                if requiresNewPairing(pairingError, duringPairing: pairingCoordinator.hasPendingPairing) {
                    let recovery = pairingCoordinator.isPaired
                        ? "If this device still appears in Remote settings on your Mac, unpair it there before scanning a new code."
                        : "Check Remote settings on your Mac for a pending or paired device before generating a new code."
                    callbacks?.onRequiresNewPairing("\(pairingError.localizedDescription) \(recovery)")
                    setLastConnectionEvent("Pairing needs attention")
                    return
                }
                let message = connectionMessage(for: error)
                setConnectionIssue(message)
                setLastConnectionEvent(message)
                if error is RemoteCredentialStoreError || isIncompatibleConnection(error) {
                    automaticRecoveryPaused = true
                    return
                }
                setIsRecovering(true)
                reconnectBackoff.failed(at: .now)
            }
        }
    }

    private func recordReconnect(_ entry: RemoteReconnectDiagnostics.Entry) {
        reconnectHistory = RemoteReconnectDiagnostics.append(entry, to: reconnectHistory)
        if let data = try? JSONEncoder().encode(reconnectHistory) {
            reconnectHistoryDefaults?.set(data, forKey: RemoteReconnectDiagnostics.historyKey)
        }
        if entry.outcome == .connected {
            recoveryStartedAt = nil
            reconnectAttempt = 0
        }
        guard entry.outcome != .cancelled else { return }
        let now = ContinuousClock.now
        if let last = reconnectLogSentAt[entry.outcome], last.duration(to: now) < .seconds(60) { return }
        reconnectLogSentAt[entry.outcome] = now
        RemotePairingTelemetry.logReconnect(entry)
    }

    private func establishConnection(
        _ record: StoredRemotePairing,
        generation: UUID
    ) async throws -> (any RemoteConnectionCandidate, RemoteSnapshot) {
        var candidate: (any RemoteConnectionCandidate)?
        let attemptID: UUID? = switch record {
        case let .preparing(attempt): attempt.id
        case let .confirming(_, id): id
        case .paired: nil
        }
        let start = ContinuousClock.now
        var reconnect = RemoteReconnectDiagnostics.Attempt()
        let networkAtStart = reconnectNetwork
        let networkRevisionAtStart = reconnectNetworkRevision
        let recoveryStart = recoveryStartedAt ?? reconnect.start
        let attemptNumber = reconnectAttempt + 1
        if attemptID == nil {
            recoveryStartedAt = recoveryStart
            reconnectAttempt = attemptNumber
        }
        var stage = RemotePairingTelemetry.Stage.localIdentity
        let trace = attemptID.map { RemotePairingTelemetry.begin(attemptID: $0) }
        var traceStatus = RemotePairingTelemetry.TraceStatus.cancelled
        defer { trace?.finish(status: traceStatus) }
        do {
            let identity = try pairingCoordinator.irohIdentityStore.loadOrCreate()
            let irohGen = nextIrohGeneration()
            let transport: any RemoteConnectionCandidate
            let stored: StoredRemoteCredential
            switch record {
            case let .preparing(attempt):
                guard attempt.legacyHelloMayHaveBeenSent != true else {
                    throw RemoteIrohTransportError.legacyPairingOutcomeUnknown
                }
                let requiresConfirmation = attempt.advertisement.requiresPairingConfirmation == true
                // A Mac with confirmation can retain an already accepted attempt after the QR expires.
                let recoveryWindow = requiresConfirmation ? RemoteWireProtocol.pairingAttemptLifetime : 0
                guard Date() < attempt.advertisement.expiresAt.addingTimeInterval(recoveryWindow) else {
                    throw RemotePairingError.expiredQRCode
                }
                pairingCoordinator.setPairingProgress("Contacting your Mac…")
                stage = .preparePairing
                let prepared = try await connectionFactory.prepare(
                    attempt, identity.secret, irohGen, UIDevice.current.name, {
                        try self.checkConnectionGeneration(generation)
                        var dispatched = attempt
                        dispatched.legacyHelloMayHaveBeenSent = true
                        try self.pairingCoordinator.savePairing(.preparing(dispatched))
                    }
                )
                stored = prepared.0
                transport = prepared.1
                candidate = transport
                stage = .saveCredential
                pairingCoordinator.setPairingProgress("Saving pairing…")
                if requiresConfirmation {
                    try checkConnectionGeneration(generation)
                    try pairingCoordinator.savePairing(.confirming(stored, attemptID: attempt.id))
                } else {
                    // Preserve a verified receipt even if the network changed, unless the user reset this attempt.
                    guard case let .preparing(currentAttempt) = pairingCoordinator.pairingRecord,
                          currentAttempt.id == attempt.id,
                          currentAttempt.legacyHelloMayHaveBeenSent == true
                    else { throw CancellationError() }
                    try pairingCoordinator.savePairing(.paired(stored))
                }
            case let .confirming(credential, _), let .paired(credential):
                stored = credential
                pairingCoordinator.setPairingProgress(pairingCoordinator.hasPendingPairing ? "Contacting your Mac…" : nil)
                stage = .dial
                transport = try await connectionFactory.open(credential, identity.secret, irohGen, &reconnect)
                candidate = transport
            }
            try checkConnectionGeneration(generation)
            if case let .confirming(_, confirmationID) = pairingCoordinator.pairingRecord {
                stage = .confirmPairing
                pairingCoordinator.setPairingProgress("Confirming pairing with your Mac…")
                try await transport.confirmPairing(attemptID: confirmationID)
                // Persist the paired credential BEFORE checking cancellation so a brief
                // `.inactive` or network path switch cannot discard a pairing the Mac
                // already committed. Still respect explicit user reset of the attempt.
                guard case let .confirming(_, currentID) = pairingCoordinator.pairingRecord,
                      currentID == confirmationID
                else { throw CancellationError() }
                stage = .saveConfirmation
                try pairingCoordinator.savePairing(.paired(stored))
                pairingCoordinator.setShowingPairing(false)
                setConnectionState(.disconnected)
                try checkConnectionGeneration(generation)
            }

            stage = .authenticate
            reconnect.enter(.authenticate)
            try await transport.authenticate()
            try checkConnectionGeneration(generation)
            authenticatedConnectionAttemptID = generation
            pairingCoordinator.updateServerAddress(transport.refreshedServerAddress, for: stored)
            stage = .initialSnapshot
            reconnect.enter(.firstSnapshot)
            pairingCoordinator.setPairingProgress("Loading chats…")
            let newSnapshot = try await transport.firstSnapshot(diagnostics: &reconnect)
            try checkConnectionGeneration(generation)
            Self.connectionLogger.info("Remote ready after \(String(describing: start.duration(to: .now)), privacy: .public)")
            if let attemptID {
                RemotePairingTelemetry.complete(attemptID: attemptID, path: transport.irohPath)
            } else {
                recordReconnect(reconnect.finish(
                    network: networkAtStart, endingNetwork: reconnectNetwork,
                    networkChanged: networkRevisionAtStart != reconnectNetworkRevision, attempt: attemptNumber,
                    recoveryStart: recoveryStart, outcome: .connected, route: transport.irohPath
                ))
            }
            traceStatus = .ok
            return (transport, newSnapshot)
        } catch {
            let path = candidate?.irohPath
            candidate?.close()
            let cancelled = Task.isCancelled || error is CancellationError
            if attemptID == nil {
                let networkChanged = networkRevisionAtStart != reconnectNetworkRevision
                let reason: RemoteReconnectDiagnostics.Reason = if cancelled {
                    networkChanged ? .networkChanged : .cancelled
                } else if error is RemoteIrohIdentityStoreError {
                    .keychainUnavailable
                } else {
                    .init(error: error, stage: reconnect.stage)
                }
                recordReconnect(reconnect.finish(
                    network: networkAtStart, endingNetwork: reconnectNetwork, networkChanged: networkChanged,
                    attempt: attemptNumber, recoveryStart: recoveryStart, outcome: cancelled ? .cancelled : .failed,
                    reason: reason, route: path
                ))
                if !cancelled {
                    Self.connectionLogger.notice("Remote reconnect failed at \(reconnect.stage.rawValue, privacy: .public): \(reason.rawValue, privacy: .public)")
                }
            }
            if !cancelled {
                if let attemptID {
                    traceStatus = .internalError
                    RemotePairingTelemetry.failure(error, stage: stage, path: path, attemptID: attemptID)
                }
                Self.connectionLogger.notice("Remote connection failed at \(stage.rawValue, privacy: .public) after \(String(describing: start.duration(to: .now)), privacy: .public)")
            }
            throw error
        }
    }

    private func consumeEvents(
        using transport: any RemoteGatewayTransport,
        generation: UUID
    ) async throws {
        while !Task.isCancelled {
            do {
                let cursor = callbacks?.currentCursor() ?? 0
                for try await event in transport.events(after: cursor) {
                    try checkConnectionGeneration(generation)
                    switch callbacks?.onEvent(event) ?? .snapshotRequired {
                    case .applied:
                        callbacks?.onAppliedEvent(event)
                    case .duplicate:
                        break
                    case .snapshotRequired:
                        throw RemoteGatewayError.snapshotRequired
                    }
                }
                try checkConnectionGeneration(generation)
                throw RemotePairingError.unavailableDesktop
            } catch RemoteGatewayError.snapshotRequired {
                try await callbacks?.onSnapshotRequired()
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func connectionMessage(for error: Error) -> String {
        if case RemoteIrohIdentityStoreError.keychain = error {
            return "Unlock this device so Remote can access its pairing identity, then retry."
        }
        if RemoteNetwork.isFrameTimeout(error) {
            return "Sync stalled. Remote will try again automatically."
        }
        if error is TransportError || (error as? RemotePairingError) == .unavailableDesktop {
            return "Couldn’t reach your Mac. Check that it’s awake and Remote is enabled."
        }
        return error.localizedDescription
    }

    private func requiresNewPairing(_ error: Error, duringPairing: Bool) -> Bool {
        switch error {
        case RemoteGatewayError.credentialRejected, RemoteIrohTransportError.localIdentityChanged,
             RemoteIrohTransportError.legacyPairingOutcomeUnknown,
             RemotePairingError.expiredQRCode:
            return true
        case let RemoteGatewayError.requestRejected(response) where duringPairing:
            return ["pairing_expired", "pairing_unavailable", "pairing_confirmation_rejected",
                    "pairing_in_progress", "already_paired"].contains(response.code)
        default:
            return false
        }
    }

    private func isIncompatibleConnection(_ error: Error) -> Bool {
        switch error {
        case RemoteIrohTransportError.bindingUnavailable, RemoteIrohTransportError.serverEndpointMismatch,
             RemoteIrohTransportError.frameTooLarge, RemoteIrohTransportError.confirmationUnavailable,
             RemoteGatewayError.protocolMismatch, RemoteWireContractError.unsupportedWireVersion,
             RemoteIrohIdentityStoreError.keychain:
            return true
        case let RemoteGatewayError.requestRejected(response):
            return response.code == "response_too_large"
        default:
            return false
        }
    }
}

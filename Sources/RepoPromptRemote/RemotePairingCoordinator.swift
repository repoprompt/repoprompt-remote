import Foundation
import Observation
import OSLog
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol

@MainActor @Observable
final class RemotePairingCoordinator {
    private(set) var pairingRecord: StoredRemotePairing?
    var showingPairing = false
    private(set) var pairingProgress: String?
    private(set) var pairingStorageUnavailable = false

    /// Retained for view compatibility; invalid QR scans now recover in-place without
    /// tearing down and recreating the camera capture controller.
    var scannerGeneration: Int { 0 }

    @ObservationIgnored let credentialStore: any RemoteCredentialStoring
    @ObservationIgnored let irohIdentityStore: RemoteIrohIdentityStore
    @ObservationIgnored private var unpairWork: RemoteUnpairWork?
    @ObservationIgnored private(set) var unpairWorkID: UUID?

    @ObservationIgnored private static let unpairLogger = Logger(subsystem: "com.repoprompt.remote", category: "Unpair")
    @ObservationIgnored private static let connectionLogger = Logger(subsystem: "com.repoprompt.remote", category: "Connection")
    @ObservationIgnored static let unpairDeadline: Duration = .seconds(5)

    init(
        credentialStore: any RemoteCredentialStoring = RemoteCredentialStore(),
        irohIdentityStore: RemoteIrohIdentityStore = RemoteIrohIdentityStore()
    ) {
        self.credentialStore = credentialStore
        self.irohIdentityStore = irohIdentityStore
    }

    var storedCredential: StoredRemoteCredential? {
        if case let .paired(credential) = pairingRecord { return credential }
        return nil
    }

    var isPaired: Bool { storedCredential != nil }

    var hasPendingPairing: Bool { pairingRecord != nil && !isPaired }

    var isUnpairing: Bool { unpairWorkID != nil }

    var canCancelPendingPairing: Bool {
        guard case let .preparing(attempt) = pairingRecord else { return false }
        return attempt.legacyHelloMayHaveBeenSent != true
    }

    var canResetPendingConfirmation: Bool {
        switch pairingRecord {
        case .confirming: true
        case let .preparing(attempt): attempt.legacyHelloMayHaveBeenSent == true
        default: false
        }
    }

    func setShowingPairing(_ value: Bool) {
        if showingPairing != value { showingPairing = value }
    }

    func setPairingProgress(_ value: String?) {
        if pairingProgress != value { pairingProgress = value }
    }

    func restorePairing() -> Result<StoredRemotePairing?, Error> {
        do {
            let loaded = try credentialStore.load()
            if pairingRecord != loaded { pairingRecord = loaded }
            if pairingStorageUnavailable { pairingStorageUnavailable = false }
            return .success(loaded)
        } catch {
            if !pairingStorageUnavailable { pairingStorageUnavailable = true }
            return .failure(error)
        }
    }

    func savePairing(_ record: StoredRemotePairing) throws {
        try credentialStore.save(record)
        if pairingRecord != record { pairingRecord = record }
    }

    func updateServerAddress(_ address: RemoteIrohEndpointAddress?, for stored: StoredRemoteCredential) {
        let binding = stored.irohBinding
        guard let address, address != binding.serverAddress else { return }
        let updated = StoredRemoteCredential(
            desktopInstanceID: stored.desktopInstanceID,
            deviceID: stored.deviceID,
            credential: stored.credential,
            irohBinding: .init(
                expectedDesktopEndpointID: binding.expectedDesktopEndpointID,
                localMobileEndpointID: binding.localMobileEndpointID,
                wireVersion: binding.wireVersion,
                serverAddress: address
            )
        )
        do {
            try savePairing(.paired(updated))
        } catch {
            Self.connectionLogger.notice("Could not persist refreshed route hints")
        }
    }

    func beginPairing(onReset: () -> Void) -> Bool {
        guard pairingRecord == nil, !pairingStorageUnavailable else { return false }
        cancelUnpairWork()
        onReset()
        setShowingPairing(true)
        return true
    }

    func handleQRCode(
        _ value: String,
        onPrepared: () -> Void,
        onError: (String) -> Void
    ) {
        guard pairingRecord == nil, !pairingStorageUnavailable else { return }
        var stage = RemotePairingTelemetry.Stage.decodeQR
        do {
            let advertisement = try RemotePairingDecoder.decode(value)
            stage = .localIdentity
            let identity = try irohIdentityStore.loadOrCreate()
            let endpointID = try RemoteIrohGatewayTransport.endpointID(for: identity.secret)
            stage = .saveAttempt
            try savePairing(.preparing(.init(id: UUID(), advertisement: advertisement, localEndpointID: endpointID)))
            setShowingPairing(false)
            onPrepared()
        } catch {
            RemotePairingTelemetry.failure(error, stage: stage)
            onError(error.localizedDescription)
        }
    }

    func cancelPairing() -> Bool {
        setShowingPairing(false)
        return pairingRecord == nil
    }

    /// Deletes local Keychain credentials first. Returns `false` if Keychain deletion
    /// fails so callers avoid revoking the Mac while local credentials remain stuck.
    @discardableResult
    func deleteLocalKeychainPairing() -> Bool {
        do {
            try credentialStore.delete()
        } catch {
            return false
        }
        do {
            try irohIdentityStore.delete()
        } catch {
            Self.unpairLogger.error("Phone Iroh identity cleanup failed")
        }
        if pairingRecord != nil { pairingRecord = nil }
        if pairingStorageUnavailable { pairingStorageUnavailable = false }
        setShowingPairing(false)
        setPairingProgress(nil)
        return true
    }

    func startUnpair(
        preferredGateway: (any RemoteGatewayTransport)?,
        nextIrohGeneration: () -> UInt64,
        onLocalCleanupSucceeded: () -> Void,
        onLocalCleanupFailed: (String) -> Void,
        onOutcome: @escaping @MainActor (RemoteUnpairRemoteOutcome) -> Void
    ) {
        guard let storedCredential else {
            preferredGateway?.close()
            return
        }

        cancelUnpairWork()

        // Read existing identity read-only before Keychain deletion; never synthesize
        // a throwaway Keychain key right before deleting it.
        let existingIdentity: RemoteIrohIdentity? = if preferredGateway == nil {
            try? irohIdentityStore.load()
        } else {
            nil
        }

        // Delete local Keychain credentials BEFORE starting remote revocation so a
        // Keychain failure never revokes the Mac while leaving the phone paired.
        guard deleteLocalKeychainPairing() else {
            preferredGateway?.close()
            onLocalCleanupFailed("The device could not remove pairing from Keychain. Unlock the device and try again.")
            return
        }

        onLocalCleanupSucceeded()

        let attempts = makeUnpairAttempts(
            stored: storedCredential,
            preferredGateway: preferredGateway,
            existingIdentity: existingIdentity,
            nextIrohGeneration: nextIrohGeneration
        )
        let workID = UUID()
        unpairWorkID = workID
        Self.unpairLogger.info("One-tap Unpair started with \(attempts.count, privacy: .public) short best-effort remote attempt(s)")

        unpairWork = RemoteUnpairCoordinator.startBestEffort(
            attempts: attempts,
            timeout: Self.unpairDeadline,
            localCleanup: {},
            onAttempt: { description in
                Self.unpairLogger.info("Attempting best-effort remote revocation over \(description, privacy: .public)")
            },
            onAttemptFailure: { description, _ in
                Self.unpairLogger.error("Best-effort Unpair attempt \(description, privacy: .public) failed")
            },
            onCompletion: { [weak self] outcome in
                Self.unpairLogger.info("Best-effort remote revocation finished: \(String(describing: outcome), privacy: .public)")
                guard let self, self.unpairWorkID == workID else { return }
                self.unpairWorkID = nil
                self.unpairWork = nil
                guard self.pairingRecord == nil else { return }
                onOutcome(outcome)
            }
        )
    }

    func cancelUnpairWork() {
        unpairWork?.cancel()
        unpairWork = nil
        unpairWorkID = nil
    }

    private func makeUnpairAttempts(
        stored: StoredRemoteCredential,
        preferredGateway: (any RemoteGatewayTransport)?,
        existingIdentity: RemoteIrohIdentity?,
        nextIrohGeneration: () -> UInt64
    ) -> [RemoteUnpairAttempt] {
        if let preferredGateway {
            return [RemoteUnpairAttempt(
                transportDescription: "Iroh",
                run: { try await preferredGateway.unpair() },
                cancel: { preferredGateway.close() }
            )]
        }

        guard let identity = existingIdentity else { return [] }
        let generation = nextIrohGeneration()
        var transport: RemoteIrohGatewayTransport?
        var cancelled = false
        return [RemoteUnpairAttempt(
            transportDescription: "Iroh reconnect",
            run: {
                let connected = try await RemoteIrohGatewayTransport.connect(
                    stored: stored,
                    identitySecret: identity.secret,
                    generation: generation
                )
                guard !cancelled else {
                    connected.close()
                    throw CancellationError()
                }
                transport = connected
                try await connected.unpair()
            },
            cancel: {
                cancelled = true
                transport?.close()
            }
        )]
    }
}

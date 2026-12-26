import Foundation
import Observation
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol

struct RemoteCommandCompletion: Equatable {
    enum Outcome: Equatable {
        case accepted
        case rejected
        case failed
    }

    let commandID: UUID
    let operation: RemoteCommandOperation
    let outcome: Outcome
}

struct RemoteCommandActivityState: Equatable {
    private(set) var inFlightIDs: Set<UUID> = []
    private(set) var completions: [UUID: RemoteCommandCompletion] = [:]

    mutating func begin(_ commandID: UUID) {
        inFlightIDs.insert(commandID)
    }

    mutating func end(_ commandID: UUID) {
        inFlightIDs.remove(commandID)
    }

    mutating func record(_ completion: RemoteCommandCompletion) {
        if completions[completion.commandID]?.outcome == .accepted {
            return
        }
        if completions.count >= 128 { completions.removeAll(keepingCapacity: true) }
        completions[completion.commandID] = completion
    }

    func completion(for commandID: UUID?) -> RemoteCommandCompletion? {
        commandID.flatMap { completions[$0] }
    }
}

struct RemoteAcceptedCommand: Equatable {
    let commandID: UUID
    let operation: RemoteCommandOperation
    let workspaceID: String?
    let sessionID: UUID?
    let runState: RemoteRunState?
    let resolvedSelection: RemoteAgentSelection?

    init(response: RemoteCommandResponse, operation: RemoteCommandOperation) {
        commandID = response.commandID
        self.operation = operation
        workspaceID = response.workspaceID
        sessionID = response.sessionID
        runState = response.runState
        resolvedSelection = response.resolvedSelection
    }
}

@MainActor @Observable
final class RemoteCommandDispatcher {
    struct Environment {
        let currentGateway: @MainActor () -> (any RemoteGatewayTransport)?
        let supportsAttachments: @MainActor () -> Bool
        let currentSessionRevision: @MainActor (UUID) -> UInt64?
        let currentPendingInteractionID: @MainActor (UUID?) -> String?
        let refreshSnapshot: @MainActor () async throws -> Void
        let refreshChatList: @MainActor () -> Void
        let refreshLatestTranscript: @MainActor (UUID, UInt64?) -> Void
        let refreshDiagnosticsIfSettingsOpen: @MainActor () -> Void
        let recordSelectionOverride: @MainActor (RemoteAgentSelection, UUID) -> Void
        let rememberModelShortcut: @MainActor (RemoteModelID) -> Void
        let recordProvisionalRoute: @MainActor (RemoteProvisionalSessionRoute) -> Void
        let recordNotificationsRegistered: @MainActor (Bool) -> Void
        let recordDraftCompletion: @MainActor (RemoteCommandCompletion) -> Void
        let presentError: @MainActor (String) -> Void
        let clearTransientError: @MainActor () -> Void
    }

    private(set) var commandActivity = RemoteCommandActivityState()
    private(set) var lastCommandCompletion: RemoteCommandCompletion?
    private(set) var lastAcceptedCommandID: UUID?
    private(set) var lastAcceptedCommand: RemoteAcceptedCommand?
    private(set) var contextBuilderResult: RemoteContextBuilderResult?

    @ObservationIgnored private var activeTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var environment: Environment?

    deinit {
        activeTasks.values.forEach { $0.cancel() }
    }

    func configure(environment: Environment) {
        self.environment = environment
    }

    var isCommandInFlight: Bool {
        !commandActivity.inFlightIDs.isEmpty
    }

    func isCommandInFlight(_ commandID: UUID?) -> Bool {
        commandID.map(commandActivity.inFlightIDs.contains) ?? false
    }

    func recordCommandCompletion(_ completion: RemoteCommandCompletion) {
        if lastCommandCompletion != completion { lastCommandCompletion = completion }
        var updated = commandActivity
        updated.record(completion)
        if commandActivity != updated { commandActivity = updated }
        environment?.recordDraftCompletion(completion)
    }

    func cancelCommand(_ commandID: UUID) {
        activeTasks[commandID]?.cancel()
        activeTasks[commandID] = nil
    }

    func cancelAllCommands() {
        activeTasks.values.forEach { $0.cancel() }
        activeTasks.removeAll()
    }

    func reset() {
        cancelAllCommands()
        let emptyActivity = RemoteCommandActivityState()
        if commandActivity != emptyActivity { commandActivity = emptyActivity }
        if lastCommandCompletion != nil { lastCommandCompletion = nil }
        if lastAcceptedCommand != nil { lastAcceptedCommand = nil }
        if lastAcceptedCommandID != nil { lastAcceptedCommandID = nil }
        if contextBuilderResult != nil { contextBuilderResult = nil }
    }

    @discardableResult
    func sendCommand(
        _ request: RemoteCommandRequest,
        attachments: [RemoteDraftAttachment] = []
    ) -> UUID {
        guard let environment else { return request.commandID }
        environment.clearTransientError()
        var started = commandActivity
        started.begin(request.commandID)
        if commandActivity != started { commandActivity = started }

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeTasks[request.commandID] = nil
                var ended = self.commandActivity
                ended.end(request.commandID)
                if self.commandActivity != ended { self.commandActivity = ended }
            }
            var dispatched = false
            do {
                guard let gateway = environment.currentGateway() else {
                    throw RemotePairingError.unavailableDesktop
                }
                if !attachments.isEmpty {
                    guard environment.supportsAttachments() else {
                        throw RemoteGatewayError.attachmentRejected("Update RepoPrompt on the Mac to send attachments.")
                    }
                    try await uploadAttachments(attachments, submissionID: request.commandID, gateway: gateway)
                }
                guard environment.currentGateway() === gateway else {
                    throw RemotePairingError.unavailableDesktop
                }
                dispatched = true
                let response = try await gateway.command(request)
                try Task.checkCancellation()
                guard environment.currentGateway() === gateway else {
                    throw RemotePairingError.unavailableDesktop
                }
                guard response.accepted else {
                    if request.operation == .configureSession || request.operation == .configureTools {
                        try? await environment.refreshSnapshot()
                    }
                    let message = await refreshedRejectionMessage(
                        request,
                        fallback: response.message ?? "The command was not accepted.",
                        environment: environment
                    )
                    recordCommandCompletion(RemoteCommandCompletion(
                        commandID: request.commandID,
                        operation: request.operation,
                        outcome: .rejected
                    ))
                    environment.presentError(message)
                    return
                }

                let accepted = RemoteAcceptedCommand(response: response, operation: request.operation)
                if lastAcceptedCommand != accepted { lastAcceptedCommand = accepted }
                if lastAcceptedCommandID != accepted.commandID { lastAcceptedCommandID = accepted.commandID }
                if let sessionID = response.sessionID ?? request.sessionID,
                   let resolvedSelection = response.resolvedSelection
                {
                    environment.recordSelectionOverride(resolvedSelection, sessionID)
                }
                if request.operation == .configureSession, request.modelID != nil,
                   let chosen = RemoteModelID(
                       response.resolvedSelection?.agentID ?? request.agentID,
                       response.resolvedSelection?.modelID ?? request.modelID
                   )
                {
                    environment.rememberModelShortcut(chosen)
                }
                if let provisional = RemoteProvisionalSessionRoute.acceptedStart(
                    response: response,
                    request: request
                ) {
                    environment.recordProvisionalRoute(provisional)
                }
                recordCommandCompletion(RemoteCommandCompletion(
                    commandID: request.commandID,
                    operation: request.operation,
                    outcome: .accepted
                ))
                if request.operation == .contextBuilder {
                    if contextBuilderResult != response.contextBuilderResult {
                        contextBuilderResult = response.contextBuilderResult
                    }
                }
                if request.operation == .registerNotifications {
                    environment.recordNotificationsRegistered(request.notificationRegistration?.relayURL != nil)
                    environment.refreshDiagnosticsIfSettingsOpen()
                    return
                }

                do {
                    try await environment.refreshSnapshot()
                    if Self.affectsChatList(request.operation) {
                        environment.refreshChatList()
                    }
                    if Self.affectsTranscript(request.operation),
                       let sessionID = response.sessionID ?? request.sessionID
                    {
                        environment.refreshLatestTranscript(
                            sessionID,
                            environment.currentSessionRevision(sessionID)
                        )
                    }
                    environment.refreshDiagnosticsIfSettingsOpen()
                } catch {
                    guard !RemoteErrorClassification.isExpectedCancellation(error) else { return }
                    environment.presentError("Command accepted, but remote state could not be refreshed: \(error.localizedDescription)")
                }
            } catch {
                if Task.isCancelled || RemoteErrorClassification.isExpectedCancellation(error) {
                    return
                }
                if request.operation == .configureSession || request.operation == .configureTools {
                    try? await environment.refreshSnapshot()
                    guard !Task.isCancelled else { return }
                }
                recordCommandCompletion(RemoteCommandCompletion(
                    commandID: request.commandID,
                    operation: request.operation,
                    outcome: .failed
                ))
                if let gatewayError = error as? RemoteGatewayError {
                    if request.operation == .respond,
                       case let .requestRejected(response) = gatewayError, response.code == "command_rejected"
                    {
                        let message = await refreshedRejectionMessage(
                            request,
                            fallback: response.message,
                            environment: environment
                        )
                        environment.presentError(message)
                    } else {
                        environment.presentError(gatewayError.localizedDescription)
                    }
                } else if dispatched {
                    environment.presentError("Couldn’t confirm the command’s outcome. Check the changes on your Mac before sending it again.")
                } else {
                    environment.presentError(error.localizedDescription)
                }
            }
        }
        activeTasks[request.commandID] = task
        return request.commandID
    }

    private static func affectsChatList(_ operation: RemoteCommandOperation) -> Bool {
        switch operation {
        case .startRun, .followUp, .resume, .steer, .cancel, .respond:
            true
        case .configureTools, .configureSession, .contextBuilder, .registerNotifications, .uploadAttachment:
            false
        }
    }

    private static func affectsTranscript(_ operation: RemoteCommandOperation) -> Bool {
        switch operation {
        case .followUp, .resume, .steer, .cancel, .respond:
            true
        case .startRun, .configureTools, .configureSession, .contextBuilder, .registerNotifications, .uploadAttachment:
            false
        }
    }

    private func refreshedRejectionMessage(
        _ request: RemoteCommandRequest,
        fallback: String,
        environment: Environment
    ) async -> String {
        guard request.operation == .respond, let interactionID = request.interactionID else { return fallback }
        do {
            try await environment.refreshSnapshot()
        } catch {
            return fallback
        }
        let currentID = environment.currentPendingInteractionID(request.sessionID)
        if currentID.flatMap(UUID.init(uuidString:)) != interactionID {
            return "That request is no longer active. The chat has been refreshed."
        }
        return fallback
    }

    private func uploadAttachments(
        _ attachments: [RemoteDraftAttachment],
        submissionID: UUID,
        gateway: any RemoteGatewayTransport
    ) async throws {
        for attachment in attachments {
            var offset = 0
            repeat {
                try Task.checkCancellation()
                let end = min(offset + RemoteAttachmentLimits.maxChunkBytes, attachment.bytes.count)
                let chunk = RemoteAttachmentChunk(
                    submissionID: submissionID,
                    attachmentID: attachment.id,
                    fileName: attachment.name,
                    fileSize: attachment.bytes.count,
                    offset: offset,
                    bytes: attachment.bytes.subdata(in: offset ..< end)
                )
                let response = try await gateway.command(.init(operation: .uploadAttachment, attachmentChunk: chunk))
                guard response.accepted else {
                    throw RemoteGatewayError.attachmentRejected(response.message ?? "The Mac rejected this attachment.")
                }
                offset = end
            } while offset < attachment.bytes.count
        }
    }
}

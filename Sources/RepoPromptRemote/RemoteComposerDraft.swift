import Foundation
import Observation
import RepoPromptRemoteProtocol

/// A nil session identifies the new-chat composer for this workspace.
struct RemoteDraftKey: Hashable {
    let workspaceID: String
    let sessionID: UUID?
}

/// Drafts stay in memory for the lifetime of the pairing or the app process.
/// Keep navigation updates independent of individual keystrokes in the composer.
@MainActor @Observable
final class RemoteComposerDraftStore {
    enum Indicator: Equatable {
        case draft
        case sending
    }

    @ObservationIgnored private var drafts: [RemoteDraftKey: RemoteComposerDraft] = [:]
    private(set) var indicators: [RemoteDraftKey: Indicator] = [:]
    private let attachmentBudget: Int

    init(attachmentBudget: Int = 2 * RemoteAttachmentLimits.maxTotalBytes) {
        self.attachmentBudget = attachmentBudget
    }

    func draft(workspaceID: String, sessionID: UUID? = nil) -> RemoteComposerDraft {
        let key = RemoteDraftKey(workspaceID: workspaceID, sessionID: sessionID)
        if let existing = drafts[key] { return existing }
        let draft = RemoteComposerDraft(key: key, store: self)
        drafts[key] = draft
        return draft
    }

    fileprivate func updateIndicator(for draft: RemoteComposerDraft) {
        let indicator: Indicator? = draft.pendingSendID != nil ? .sending : draft.hasContent ? .draft : nil
        if indicators[draft.key] != indicator { indicators[draft.key] = indicator }
    }

    fileprivate func canRetain(_ file: RemoteDraftAttachment) -> Bool {
        let retained = drafts.values.reduce(0) { $0 + $1.attachmentBytes }
        return retained + file.bytes.count <= attachmentBudget
    }

    func record(_ completion: RemoteCommandCompletion) {
        for draft in drafts.values { draft.record(completion) }
    }

    func removeAll() {
        for draft in drafts.values { draft.invalidate() }
        drafts.removeAll()
        indicators.removeAll()
    }
}

@MainActor @Observable
final class RemoteComposerDraft {
    let key: RemoteDraftKey
    @ObservationIgnored private weak var store: RemoteComposerDraftStore?

    var message = "" {
        didSet {
            if oldValue.isEmpty != message.isEmpty { store?.updateIndicator(for: self) }
        }
    }
    var workflowID: String? { didSet { store?.updateIndicator(for: self) } }
    var interviewFirst = false { didSet { store?.updateIndicator(for: self) } }
    var selection: RemoteAgentSelection? { didSet { store?.updateIndicator(for: self) } }
    private(set) var files: [RemoteDraftAttachment] = [] {
        didSet { store?.updateIndicator(for: self) }
    }
    private(set) var isLoading = false
    @ObservationIgnored private var loadID: UUID?
    @ObservationIgnored private var submittedMessage: String?
    private(set) var pendingSendID: UUID? {
        didSet { store?.updateIndicator(for: self) }
    }
    var pendingCancelID: UUID?
    var pendingConfigurationID: UUID?

    fileprivate init(key: RemoteDraftKey, store: RemoteComposerDraftStore) {
        self.key = key
        self.store = store
    }

    var hasContent: Bool {
        !message.isEmpty || !files.isEmpty || workflowID != nil || interviewFirst || selection != nil
    }

    fileprivate var attachmentBytes: Int {
        files.reduce(0) { $0 + $1.bytes.count }
    }

    func beginSend(_ id: UUID) {
        submittedMessage = message
        pendingSendID = id
    }

    fileprivate func record(_ completion: RemoteCommandCompletion) {
        if completion.commandID == pendingCancelID { pendingCancelID = nil }
        if completion.commandID == pendingConfigurationID { pendingConfigurationID = nil }
        guard completion.commandID == pendingSendID else { return }
        if completion.outcome == .accepted {
            if message == submittedMessage {
                resetContent()
            } else {
                files.removeAll()
            }
        }
        submittedMessage = nil
        pendingSendID = nil
    }

    func discard() {
        guard pendingSendID == nil else { return }
        resetContent()
    }

    fileprivate func invalidate() {
        store = nil
        submittedMessage = nil
        pendingSendID = nil
        pendingCancelID = nil
        pendingConfigurationID = nil
        resetContent()
    }

    private func resetContent() {
        loadID = nil
        isLoading = false
        message = ""
        workflowID = nil
        interviewFirst = false
        selection = nil
        files.removeAll()
    }

    func remove(_ id: UUID) {
        guard pendingSendID == nil else { return }
        files.removeAll { $0.id == id }
    }

    func load<Selection>(
        _ selections: [Selection],
        read: (Selection) async throws -> RemoteDraftAttachment,
        onError: (String) -> Void
    ) async {
        guard store != nil, pendingSendID == nil, !isLoading, !selections.isEmpty else { return }
        let id = UUID()
        loadID = id
        isLoading = true
        defer {
            if loadID == id {
                loadID = nil
                isLoading = false
            }
        }
        var firstError: Error?
        for selection in selections {
            guard !Task.isCancelled, loadID == id else { return }
            guard files.count < RemoteAttachmentLimits.maxCount else {
                firstError = firstError ?? RemoteAttachmentPickerError.tooMany
                break
            }
            do {
                let attachment = try await read(selection)
                try Task.checkCancellation()
                guard loadID == id, let store else { return }
                guard attachmentBytes + attachment.bytes.count <= RemoteAttachmentLimits.maxTotalBytes else {
                    throw RemoteAttachmentPickerError.totalLimit
                }
                guard store.canRetain(attachment) else {
                    throw RemoteAttachmentPickerError.draftLimit
                }
                files.append(attachment)
            } catch is CancellationError {
                return
            } catch {
                firstError = firstError ?? error
            }
        }
        if loadID == id, let firstError { onError(firstError.localizedDescription) }
    }
}

extension RemoteAppModel {
    func launchSelection(for draft: RemoteComposerDraft) -> RemoteAgentSelection? {
        RemoteLaunchSelection.resolve(
            draft: draft.selection,
            desktopDefault: agentCatalogMetadata?.defaultSelection,
            agents: agentCatalog
        )
    }

    /// Resolve the destination from the draft, even if the selected chat changes while sending.
    func sendDraft(_ draft: RemoteComposerDraft, runState: RemoteRunState?) {
        let message = draft.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = draft.key
        guard canControlChat, draft.pendingSendID == nil, draft.pendingConfigurationID == nil,
              !draft.isLoading, !message.isEmpty || !draft.files.isEmpty,
              draft.files.isEmpty || canSendAttachments,
              composerDrafts.draft(workspaceID: key.workspaceID, sessionID: key.sessionID) === draft
        else { return }

        let id: UUID
        if let sessionID = key.sessionID {
            id = continueChat(
                sessionID: sessionID, workspaceID: key.workspaceID, message: message,
                runState: runState, attachments: draft.files
            )
        } else {
            let selection = agentCatalogMetadata?.supportsStartSelection == true ? launchSelection(for: draft) : nil
            id = startRun(
                in: key.workspaceID, message: message,
                workflowID: RemoteWorkflowCatalogOrdering.reconciledSelection(draft.workflowID, in: workflowCatalog),
                agentID: selection?.agentID, modelID: selection?.modelID, reasoningEffort: selection?.reasoningEffort,
                interviewFirst: draft.interviewFirst, attachments: draft.files
            )
        }
        draft.beginSend(id)
        // A changed run state can reject a continuation synchronously.
        if let completion = commandActivity.completion(for: id) { draft.record(completion) }
    }
}

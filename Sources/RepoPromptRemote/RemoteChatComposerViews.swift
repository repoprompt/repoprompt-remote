import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteChatComposer: View {
    static let transcriptFadeHeight: CGFloat = 10

    @EnvironmentObject private var model: RemoteAppModel
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteTranscriptStore.self) private var transcriptStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor

    let draft: RemoteComposerDraft
    let runState: RemoteRunState?
    @FocusState private var isInputFocused: Bool

    private var sessionID: UUID? { draft.key.sessionID }

    private var session: SessionRow? {
        guard let sessionID else { return nil }
        return sessionStore.session(id: sessionID)
    }

    private var policy: RemoteComposerPolicy {
        guard let runState else { return .newChat }
        return .resolve(runState: runState, pendingInteraction: session?.pendingInteraction)
    }

    private var canDraftChat: Bool { sessionStore.canDraftChat }

    private var canControlChat: Bool {
        connectionSupervisor.connectionState == .connected && canDraftChat
    }

    private var canSendAttachments: Bool {
        sessionStore.agentCatalogMetadata?.supportsAttachments == true && canControlChat
    }

    private var savedConfiguration: RemoteChatConfiguration? {
        sessionID.flatMap { transcriptStore.timeline(for: $0)?.chatConfiguration }
    }

    private var configurationControls: RemoteSessionConfigurationControls? {
        guard sessionStore.agentCatalogMetadata?.supportsSessionConfiguration == true else { return nil }
        if let controls = session?.configurationControls { return controls }
        guard let savedConfiguration,
              savedConfiguration.selection.agentID == selection?.agentID,
              savedConfiguration.selection.modelID == selection?.modelID
        else { return nil }
        return savedConfiguration.controls
    }

    private var selection: RemoteAgentSelection? {
        if let sessionID {
            if let override = sessionStore.selectionOverridesBySessionID[sessionID] { return override }
            if let session, let agent = session.agent, let modelID = session.model {
                return RemoteAgentSelection(agentID: agent, modelID: modelID, reasoningEffort: session.reasoningEffort)
            }
            return savedConfiguration?.selection
        }
        return RemoteLaunchSelection.resolve(
            draft: draft.selection,
            desktopDefault: sessionStore.agentCatalogMetadata?.defaultSelection,
            agents: sessionStore.agentCatalog
        )
    }

    private var restrictionNotice: (message: String, systemImage: String, emphasized: Bool)? {
        if policy.isInteractionBlocking {
            return ("Respond to the request above", "arrow.up", true)
        }
        if !canDraftChat {
            if connectionSupervisor.connectionState != .connected && sessionStore.snapshot == nil {
                return ("Offline. Reconnect to send.", "wifi.slash", false)
            }
            return ("Set Remote’s authority to Control on your Mac to send messages.", "lock.fill", false)
        }
        if !canControlChat {
            return ("Offline. Reconnect to send.", "wifi.slash", false)
        }
        if !draft.files.isEmpty && !policy.canAttach {
            return ("Wait for the current run to finish or remove attachments to send.", "paperclip", false)
        }
        if !draft.files.isEmpty && !canSendAttachments {
            return ("Update RepoPrompt on your Mac to send attachments.", "paperclip", false)
        }
        return nil
    }

    private var isInputDisabled: Bool {
        !canDraftChat || policy.primaryOperation == nil || draft.pendingSendID != nil || draft.isLoading
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let notice = restrictionNotice {
                Label(notice.message, systemImage: notice.systemImage)
                    .font(notice.emphasized ? .caption.weight(.semibold) : .caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 2)
            }

            if !draft.files.isEmpty {
                RemoteAttachmentDraftStrip(draft: draft, isSending: draft.pendingSendID != nil)
            }

            RemoteComposerInputField(
                draft: draft,
                isDisabled: isInputDisabled,
                isInputFocused: $isInputFocused
            )

            RemoteComposerControls(
                draft: draft,
                selection: selection,
                controls: configurationControls,
                policy: policy,
                canControlChat: canControlChat,
                canSendAttachments: canSendAttachments,
                send: send
            )
        }
        .padding(EdgeInsets(top: 6, leading: 6, bottom: 1, trailing: 6))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(maxWidth: RemoteConversationLayout.maxWidth)
        .frame(maxWidth: .infinity)
        .background {
            if sessionID != nil {
                Rectangle()
                    .fill(.regularMaterial)
                    .overlay(alignment: .bottom) {
                        Color.remoteChatBackground.opacity(0.45)
                    }
                    .mask {
                        LinearGradient(
                            stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.70)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .padding(.top, -Self.transcriptFadeHeight)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .allowsHitTesting(false)
            } else {
                Color.remoteChatBackground.ignoresSafeArea(.container, edges: .bottom)
            }
        }
    }

    private func send() {
        let hasText = !draft.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard canControlChat,
              policy.primaryOperation != nil,
              hasText || !draft.files.isEmpty,
              draft.files.isEmpty || (policy.canAttach && canSendAttachments),
              !draft.isLoading,
              draft.pendingSendID == nil,
              draft.pendingConfigurationID == nil
        else { return }
        isInputFocused = false
        model.sendDraft(draft, runState: runState)
    }
}

/// Dedicated leaf input view so typing into `draft.message` never invalidates
/// `RemoteAttachmentDraftStrip` or `RemoteComposerControls`.
private struct RemoteComposerInputField: View {
    @Bindable var draft: RemoteComposerDraft
    let isDisabled: Bool
    let isInputFocused: FocusState<Bool>.Binding

    var body: some View {
        TextField("Send a Message...", text: $draft.message, prompt: Text(""), axis: .vertical)
            .lineLimit(1...7)
            .textFieldStyle(.plain)
            .font(.footnote)
            .multilineTextAlignment(.leading)
            .focused(isInputFocused)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .remoteInputPrompt("Send a Message...", isEmpty: draft.message.isEmpty)
            .padding(.horizontal, 4)
            .disabled(isDisabled)
    }
}

/// Dedicated leaf send button so `draft.message` keystrokes only re-evaluate
/// this button and `RemoteComposerInputField`.
private struct RemoteComposerSendButton: View {
    let draft: RemoteComposerDraft
    let canControlChat: Bool
    let canSendAttachments: Bool
    let policy: RemoteComposerPolicy
    let buttonHeight: CGFloat
    let send: () -> Void

    private var canSend: Bool {
        let hasText = !draft.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return canControlChat && policy.primaryOperation != nil
            && (hasText || !draft.files.isEmpty)
            && (draft.files.isEmpty || (policy.canAttach && canSendAttachments))
            && !draft.isLoading
            && draft.pendingSendID == nil
            && draft.pendingConfigurationID == nil
    }

    var body: some View {
        Button(action: send) {
            Group {
                if draft.pendingSendID != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.up")
                }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(canSend ? Color.black : Color.secondary)
            .frame(width: buttonHeight, height: buttonHeight)
            .background(canSend ? Color.remoteOrangeFill : Color.primary.opacity(0.09), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .buttonStyle(.plain)
        .disabled(!canSend)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel(draft.pendingSendID != nil ? "Sending" : policy.canCancel ? policy.primaryLabel : "Send")
    }
}

private struct RemoteComposerControls: View {
    @EnvironmentObject private var model: RemoteAppModel
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteModelShortcuts.self) private var modelShortcuts
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var pickerMode: RemoteModelPicker.Mode?
    @State private var catalogCache = RemoteModelCatalog.Cache()

    let draft: RemoteComposerDraft
    let selection: RemoteAgentSelection?
    let controls: RemoteSessionConfigurationControls?
    let policy: RemoteComposerPolicy
    let canControlChat: Bool
    let canSendAttachments: Bool
    let send: () -> Void

    private var workspaceID: String { draft.key.workspaceID }
    private var sessionID: UUID? { draft.key.sessionID }
    private var isPending: Bool { draft.pendingSendID != nil || draft.pendingConfigurationID != nil }
    private var supportsStartSelection: Bool {
        sessionID == nil && sessionStore.agentCatalogMetadata?.supportsStartSelection == true
    }
    private var canChangeSelection: Bool { canControlChat && !isPending && !policy.canCancel }
    private var buttonHeight: CGFloat { typeSize.isAccessibilitySize ? 36 : 28 }

    private var modelAccess: RemoteModelAccess {
        RemoteModelAccess(
            currentAgentID: selection?.agentID, controls: controls,
            supportsStartSelection: supportsStartSelection, isEnabled: canChangeSelection
        )
    }

    private var selectedAgent: RemoteAgentDescriptor? {
        sessionStore.agentCatalog.first { $0.id == selection?.agentID }
    }

    private var selectedModel: RemoteModelDescriptor? {
        selectedAgent?.modelDescriptors?.first { $0.id == selection?.modelID }
    }

    private var toolCatalog: RemoteToolCatalog? {
        guard let catalog = sessionStore.agentCatalogMetadata?.toolCatalog, catalog.providerID == selection?.agentID else {
            return nil
        }
        return catalog
    }

    private var hasSelectableModel: Bool {
        let access = modelAccess
        return sessionStore.agentCatalog.contains { agent in
            agent.isAvailable && agent.modelDescriptors?.contains {
                $0.isAvailable && access.allows($0.id, for: agent.id)
            } == true
        }
    }

    private var effortOptions: [RemoteReasoningEffortDescriptor] {
        selectedModel?.reasoningEfforts ?? []
    }

    private func canSelectEffort(_ effortID: String) -> Bool {
        canChangeSelection && (controls?.reasoningEffort.isMutable ?? supportsStartSelection)
            && (controls?.reasoningEffort.allowedValueIDs.contains(effortID) ?? true)
    }

    var body: some View {
        let separateModelRow = typeSize.isAccessibilitySize || (widthClass == .compact && policy.canCancel && toolCatalog != nil)
        VStack(alignment: .leading, spacing: 2) {
            if separateModelRow { modelPickerButton }
            HStack(spacing: widthClass == .compact ? 0 : 3) {
                RemoteAttachmentPicker(
                    draft: draft,
                    buttonHeight: buttonHeight,
                    isEnabled: policy.canAttach && canSendAttachments && draft.pendingSendID == nil,
                    onError: model.presentError
                )
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)

                if !separateModelRow { modelPickerButton }
                if !effortOptions.isEmpty || selection?.reasoningEffort != nil {
                    reasoningMenu.layoutPriority(1)
                }
                if let toolCatalog {
                    RemoteToolsButton(
                        catalog: toolCatalog,
                        providerName: selectedAgent?.displayName,
                        isPending: isPending,
                        canEdit: canControlChat,
                        onToggle: toggleTool
                    )
                    .layoutPriority(1)
                }

                // Give model names the remaining width before wrapping.
                Spacer(minLength: 0).layoutPriority(-1)

                if let sessionID, policy.canCancel && canControlChat {
                    Button {
                        guard draft.pendingCancelID == nil else { return }
                        draft.pendingCancelID = model.cancel(sessionID: sessionID, workspaceID: workspaceID)
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.remoteFailure)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(draft.pendingCancelID != nil)
                    .accessibilityLabel("Cancel run")
                }

                RemoteComposerSendButton(
                    draft: draft,
                    canControlChat: canControlChat,
                    canSendAttachments: canSendAttachments,
                    policy: policy,
                    buttonHeight: buttonHeight,
                    send: send
                )
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var modelPickerButton: some View {
        Button {
            pickerMode = .browse
        } label: {
            RemoteComposerControlLabel(title: modelLabel, lineLimit: typeSize.isAccessibilitySize ? 3 : 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model")
        .accessibilityValue(modelLabel)
        .disabled(!hasSelectableModel)
        .contextMenu {
            ForEach(quickChoices) { choice in
                Button {
                    choose(choice.id)
                } label: {
                    Label(
                        "\(choice.name) · \(choice.detail)",
                        systemImage: modelShortcuts.favorites.contains(choice.id) ? "star.fill" : "clock"
                    )
                }
            }
            Button { pickerMode = .search } label: {
                Label("Search models", systemImage: "magnifyingglass")
            }
        }
        .popover(item: $pickerMode) { mode in
            RemoteModelPicker(
                mode: mode,
                catalog: catalog,
                current: currentID,
                shortcuts: modelShortcuts,
                onSelect: choose
            )
            .tint(Color.remoteWarmOrange)
        }
    }

    private var currentID: RemoteModelID? {
        RemoteModelID(selection?.agentID, selection?.modelID)
    }

    private var catalog: RemoteModelCatalog {
        catalogCache.catalog(agents: sessionStore.agentCatalog, access: modelAccess)
    }

    private var quickChoices: [RemoteModelCatalog.Choice] {
        guard !modelShortcuts.favorites.isEmpty || !modelShortcuts.recent.isEmpty else { return [] }
        return catalog.quickAccess(current: currentID, favorites: modelShortcuts.favorites, recent: modelShortcuts.recent)
            .filter { $0.id != currentID }
    }

    private func choose(_ id: RemoteModelID) {
        guard id != currentID, catalog.contains(id) else { return }
        if let sessionID {
            draft.pendingConfigurationID = model.configureSession(
                sessionID: sessionID, workspaceID: workspaceID, agentID: id.agentID, modelID: id.modelID
            )
        } else {
            draft.selection = RemoteAgentSelection(agentID: id.agentID, modelID: id.modelID)
            modelShortcuts.remember(id)
        }
    }

    private func toggleTool(_ setting: RemoteToolSettingDescriptor, enabled: Bool, revision: Int) {
        guard canControlChat, !isPending else { return }
        draft.pendingConfigurationID = model.configureTool(
            workspaceID: workspaceID, sessionID: sessionID, settingID: setting.id,
            enabled: enabled, expectedRevision: revision
        )
    }

    private func configureReasoningEffort(_ reasoningEffortID: String) {
        guard canSelectEffort(reasoningEffortID) else { return }
        if let sessionID {
            draft.pendingConfigurationID = model.configureSession(
                sessionID: sessionID,
                workspaceID: workspaceID,
                reasoningEffort: reasoningEffortID
            )
        } else if let selection {
            draft.selection = RemoteAgentSelection(
                agentID: selection.agentID,
                modelID: selection.modelID,
                reasoningEffort: reasoningEffortID
            )
        }
    }

    private var reasoningMenu: some View {
        Menu {
            ForEach(effortOptions, id: \.id) { effort in
                Button {
                    configureReasoningEffort(effort.id)
                } label: {
                    HStack {
                        Text(effort.displayName)
                        if effort.id == selection?.reasoningEffort {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .disabled(!canSelectEffort(effort.id))
            }
        } label: {
            RemoteComposerControlLabel(title: effortLabel)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reasoning level")
        .accessibilityValue(effortLabel)
        .disabled(!effortOptions.contains { canSelectEffort($0.id) })
    }

    private var modelLabel: String {
        RemoteLaunchSelection.modelLabel(selectedModel?.displayName ?? selection?.modelID ?? "Model")
    }

    private var effortLabel: String {
        effortOptions.first(where: { $0.id == selection?.reasoningEffort })?.displayName
            ?? selection?.reasoningEffort?.capitalized
            ?? "Reasoning"
    }
}

private enum RemoteToolCatalogCategories {
    struct SectionGroup: Identifiable {
        let id: String
        let title: String
        let settings: [RemoteToolSettingDescriptor]
    }

    static func groupedSections(from settings: [RemoteToolSettingDescriptor]) -> [SectionGroup] {
        var orderedCategories: [String] = []
        var grouped: [String: [RemoteToolSettingDescriptor]] = [:]
        for setting in settings {
            let category = setting.category.isEmpty ? "tools" : setting.category
            if grouped[category] == nil {
                orderedCategories.append(category)
                grouped[category] = []
            }
            grouped[category, default: []].append(setting)
        }
        return orderedCategories.compactMap { category in
            guard let items = grouped[category], !items.isEmpty else { return nil }
            return SectionGroup(id: category, title: displayTitle(for: category), settings: items)
        }
    }

    static func displayTitle(for category: String) -> String {
        switch category.lowercased() {
        case "tools":
            return "Tools"
        case "mcp_servers":
            return "MCP Servers"
        default:
            return category
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .split(separator: " ")
                .map { word in
                    let lower = word.lowercased()
                    return lower == "mcp" ? "MCP" : lower.capitalized
                }
                .joined(separator: " ")
        }
    }
}

private struct RemoteToolsButton: View {
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var typeSize
    let catalog: RemoteToolCatalog
    let providerName: String?
    let isPending: Bool
    let canEdit: Bool
    let onToggle: (RemoteToolSettingDescriptor, Bool, Int) -> Void
    @State private var isPresented = false

    private var navigationTitle: String {
        if let providerName, !providerName.isEmpty {
            return "\(providerName) Tools"
        }
        return "Tools"
    }

    var body: some View {
        Button {
            isPresented = true
        } label: {
            if widthClass == .compact || typeSize >= .xxLarge {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.footnote.weight(.medium))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            } else {
                RemoteComposerControlLabel(title: "Tools")
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Tools")
        .popover(isPresented: $isPresented) {
            let sections = RemoteToolCatalogCategories.groupedSections(from: catalog.settings)
            NavigationStack {
                RemoteCompactList {
                    ForEach(sections) { section in
                        Section(section.title) {
                            ForEach(section.settings) { setting in
                                Toggle(setting.displayName, isOn: Binding(
                                    get: { setting.isEnabled },
                                    set: { enabled in
                                        onToggle(setting, enabled, catalog.revision)
                                    }
                                ))
                                .disabled(isPending || !canEdit || !catalog.isMutable || !setting.isMutable || setting.isRequired)
                            }
                        }
                    }
                    if let reason = catalog.unavailableReason {
                        Text(reason).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle(navigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if isPending {
                        ToolbarItem(placement: .topBarLeading) {
                            ProgressView().controlSize(.small)
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { isPresented = false }
                    }
                }
            }
            .frame(idealWidth: 354, idealHeight: 404)
            .presentationCompactAdaptation(.sheet)
            .presentationDetents([.medium, .large])
        }
    }
}

private struct RemoteComposerControlLabel: View {
    let title: String
    var lineLimit: Int = 1

    var body: some View {
        HStack(spacing: 2) {
            Text(title)
                .lineLimit(lineLimit)
                .truncationMode(.middle)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.primary)
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.remoteWarmOrange)
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, 2)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .transaction {
            $0.animation = nil
            $0.disablesAnimations = true
        }
    }
}

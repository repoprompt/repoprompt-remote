import RepoPromptRemoteProtocol
import SwiftUI

/// Only a completed lookup for this workspace can supply the toggle's recovery ID.
struct WorkspaceVoiceStartMode: Equatable {
    let recovery: RemoteWorkspaceVoiceRecovery?

    init(workspaceID: UUID, supportsRecovery: Bool, recoveryWorkspaceID: UUID?, recovery: RemoteWorkspaceVoiceRecovery?) {
        self.recovery = supportsRecovery && recoveryWorkspaceID == workspaceID ? recovery : nil
    }

    enum Action: Equatable {
        case start
        case resume(UUID)
        case confirmDiscard(UUID)
    }

    func action(recover: Bool) -> Action {
        guard let recovery else { return .start }
        return recover ? .resume(recovery.id) : .confirmDiscard(recovery.id)
    }
}

struct RemoteWorkspaceVoiceView: View {
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @EnvironmentObject private var model: RemoteAppModel
    @EnvironmentObject private var voice: RemoteWorkspaceVoiceController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var checkedQuery: RecoveryQuery?
    let selectedWorkspaceID: String?

    /// Resolves the active voice scope reactively from `sessionStore` so reconnects,
    /// workspace renames, and selection changes update immediately while the sheet is open.
    private var liveScope: RemoteWorkspaceVoiceController.Scope? {
        if voice.isInCall, let activeScope = voice.scope {
            if let liveWorkspace = sessionStore.workspaces.first(where: { UUID(uuidString: $0.workspaceID) == activeScope.id }),
               let refreshed = RemoteWorkspaceVoiceController.Scope(liveWorkspace)
            {
                return refreshed
            }
            return activeScope
        }
        let workspace = selectedWorkspaceID.flatMap { id in
            sessionStore.workspaces.first(where: { $0.workspaceID == id })
        } ?? sessionStore.workspaces.first(where: \.isOpen) ?? sessionStore.workspaces.first
        return workspace.flatMap(RemoteWorkspaceVoiceController.Scope.init)
    }

    private var unavailableReason: String? {
        _ = connectionSupervisor.connectionState
        _ = sessionStore.workspaces
        _ = sessionStore.agentCatalogMetadata
        return model.workspaceVoiceUnavailableReason(for: liveScope?.id)
    }

    private var supportsRecovery: Bool {
        sessionStore.agentCatalogMetadata?.supportsWorkspaceVoiceRecovery == true
    }

    private struct RecoveryQuery: Equatable {
        let workspaceID: UUID?
        let canQuery: Bool
        let foreground: Bool
        let idle: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)

            if let scope = liveScope {
                Label(scope.name, systemImage: "folder")
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }

            switch voice.phase {
            case .idle:
                ScrollView {
                    startContent(message: "Talk to any chat in this workspace.", title: "Start voice")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 16)
                }
                .scrollBounceBehavior(.basedOnSize)
            case .connecting:
                ScrollView {
                    VStack(spacing: 12) {
                        ProgressView(voice.connectionMessage ?? "Connecting to Codex voice…")
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 24)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                }
                .scrollBounceBehavior(.basedOnSize)
                endButton("Cancel")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            case .connected:
                liveContent
                HStack(spacing: 8) {
                    let talking = voice.audioMode == .conversation
                    Button {
                        if talking { voice.pause() } else { voice.resume() }
                    } label: {
                        Label(talking ? "Pause" : "Resume", systemImage: talking ? "pause.fill" : "mic.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!talking && voice.audioBlocked)
                    .accessibilityHint(talking ? "Releases the microphone and pauses conversation" : "Turns the microphone back on")
                    endButton("End")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            case let .failed(message):
                ScrollView {
                    startContent(message: message, title: "Try again")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 16)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .font(.footnote)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: recoveryQuery) {
            let query = recoveryQuery
            checkedQuery = nil
            guard query.foreground, query.idle, query.canQuery, let scope = liveScope else { return }
            await voice.loadRecovery(in: scope, model: model)
            guard !Task.isCancelled, query == recoveryQuery else { return }
            checkedQuery = query
        }
    }

    private var recoveryQuery: RecoveryQuery {
        RecoveryQuery(
            workspaceID: liveScope?.id,
            canQuery: supportsRecovery && unavailableReason == nil,
            foreground: scenePhase == .active,
            idle: !voice.isInCall && !voice.isEnding
        )
    }

    private var header: some View {
        HStack {
            Text("Workspace Voice")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.callout.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hide voice controls")
        }
    }

    private func startContent(message: String, title: String) -> some View {
        VStack(spacing: 12) {
            if let scope = liveScope, unavailableReason == nil {
                let mode = WorkspaceVoiceStartMode(
                    workspaceID: scope.id,
                    supportsRecovery: supportsRecovery,
                    recoveryWorkspaceID: voice.recoveryWorkspaceID,
                    recovery: checkedQuery == recoveryQuery ? voice.recovery : nil
                )
                CallControls(scope: scope, mode: mode, message: message, title: title, canSave: supportsRecovery)
                    .id(scope.id)
                    .id(mode.recovery?.id)
                    .disabled(voice.isEnding)
                if checkedQuery == recoveryQuery, let error = voice.recoveryError, voice.recoveryWorkspaceID == scope.id {
                    Text(error).foregroundStyle(.secondary)
                }
            } else {
                Text(unavailableReason ?? message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private struct CallControls: View {
        @EnvironmentObject private var model: RemoteAppModel
        @EnvironmentObject private var voice: RemoteWorkspaceVoiceController
        let scope: RemoteWorkspaceVoiceController.Scope
        let mode: WorkspaceVoiceStartMode
        let message: String
        let title: String
        let canSave: Bool
        @State private var recover = false
        @State private var confirmDiscard = false
        @State private var confirmSaving = false

        var body: some View {
            if let recovery = mode.recovery {
                Toggle("Recover interrupted conversation", isOn: $recover)
                Text("Last active \(recovery.updatedAt.formatted(.relative(presentation: .named))). Recovered calls are read-only.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                startButton
                    .confirmationDialog("Discard the interrupted conversation?", isPresented: $confirmDiscard) {
                        Button("Discard and start new", role: .destructive) {
                            voice.start(in: scope, model: model, replacing: recovery.id)
                        }
                    } message: {
                        Text("Starting a new call removes the saved conversation from your Mac.")
                    }
            } else {
                Text(message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                startButton
                    .contextMenu {
                        if canSave {
                            Button("Save text for this call…") { confirmSaving = true }
                        }
                    }
                    .confirmationDialog("Save text for this call?", isPresented: $confirmSaving) {
                        Button("Save and start voice") {
                            voice.start(in: scope, model: model, saveForRecovery: true)
                        }
                    } message: {
                        Text("Your Mac keeps recent conversation text for up to 24 hours so you can resume if interrupted. Avoid sharing sensitive information.")
                    }
            }
        }

        private var startButton: some View {
            Button {
                switch mode.action(recover: recover) {
                case .start: voice.start(in: scope, model: model)
                case let .resume(id): voice.start(in: scope, model: model, resume: id)
                case .confirmDiscard: confirmDiscard = true
                }
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(Color.remoteWarmOrange, in: Circle())
                    Text(recover ? "Resume voice" : title)
                        .font(.footnote.weight(.semibold))
                }
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 68)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var activityLabel: String {
        switch voice.audioMode {
        case .standby: "Standby · Microphone off"
        case .announcement: "Playing an update · Microphone off"
        case .conversation: voice.activity?.displayLabel ?? "Voice connected"
        }
    }

    private var workingChatLabel: String? {
        guard let id = voice.workingChatID, let workspaceID = liveScope?.id,
              let chat = sessionStore.snapshot?.sessions.first(where: {
                  $0.sessionID == id && UUID(uuidString: $0.workspaceID) == workspaceID
              })
        else { return nil }
        let name = chat.sessionName ?? "Chat"
        if chat.pendingInteraction?.kind == .approval { return "\(name) is waiting for approval" }
        if chat.pendingInteraction != nil { return "\(name) needs your input" }
        return switch chat.runState {
        case .opening: "Opening \(name)…"
        case .working: "\(name) is working"
        case .waitingForInput, .blocked: "\(name) is waiting for input"
        case .completed: "\(name) finished"
        case .failed: "\(name) encountered an error"
        case .cancelled: "\(name) was cancelled"
        case .idle: nil
        }
    }

    private var liveContent: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 10) {
                    VStack(spacing: 4) {
                        Image(systemName: "waveform")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(Color.remoteWarmOrange)
                            .accessibilityHidden(true)
                        Text(activityLabel)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if let message = voice.audioMessage {
                            Text(message)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                        }
                        if let workingChatLabel {
                            Text(workingChatLabel)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)

                    LazyVStack(spacing: 8) {
                        ForEach(voice.transcript) { line in
                            transcriptBubble(for: line)
                                .id(line.id)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .onChange(of: voice.transcript.last?.id) { _, id in
                if let id {
                    if reduceMotion {
                        scroll.scrollTo(id, anchor: .bottom)
                    } else {
                        withAnimation(.easeOut(duration: 0.2)) {
                            scroll.scrollTo(id, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    private func transcriptBubble(for line: RemoteWorkspaceVoiceLine) -> some View {
        let isUser = line.speaker == .user
        let speakerLabel = isUser ? "You" : "Workspace Voice"

        return HStack(spacing: 0) {
            if isUser {
                Spacer(minLength: 36)
            }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 3) {
                Text(speakerLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isUser ? Color.remoteWarmOrange : .secondary)
                    .accessibilityHidden(true)
                Text(line.text)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isUser ? Color.remoteUserBubble : Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                if !isUser {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                }
            }
            if !isUser {
                Spacer(minLength: 36)
            }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(speakerLabel): \(line.text)")
    }

    private func endButton(_ title: String) -> some View {
        Button(role: .destructive) {
            voice.end()
        } label: {
            Label(title, systemImage: "phone.down.fill")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
    }
}

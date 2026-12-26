import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(RemoteSessionStore.self) private var sessionStore
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @Environment(RemotePairingCoordinator.self) private var pairingCoordinator
    @Environment(RemoteNotificationManager.self) private var notificationManager
    @EnvironmentObject private var model: RemoteAppModel
    @AppStorage(RemoteAppearance.storageKey) private var appearance = RemoteAppearance.system
    @State private var showingUnpairConfirmation = false

    private var notificationRelayURLBinding: Binding<String> {
        Binding(
            get: { notificationManager.notificationRelayURL },
            set: { notificationManager.notificationRelayURL = $0 }
        )
    }

    var body: some View {
        NavigationStack {
            RemoteCompactList {
                Section("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(RemoteAppearance.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    LabeledContent("Voice", value: "ChatGPT")
                } header: {
                    Text("Workspace Voice")
                } footer: {
                    Text("To change the voice, open ChatGPT settings for the account you use with Codex on your Mac. Your choice also applies in ChatGPT.")
                }

                if pairingCoordinator.isPaired {
                    Section {
                        LabeledContent(
                            "Desktop authority",
                            value: sessionStore.snapshot.map {
                                RemoteAppModel.Authority($0.authorization.defaultLevel).rawValue.capitalized
                            } ?? "Unknown"
                        )
                    } footer: {
                        Text("Your Mac enforces authorization for every command. Only your Mac can change this level.")
                    }

                    Section("Pairing") {
                        LabeledContent(
                            "Status",
                            value: connectionSupervisor.connectionStatusLabel
                        )
                        if connectionSupervisor.connectionState != .connected {
                            Button("Reconnect") { model.retryConnection() }
                        }
                        Button("Unpair", role: .destructive) {
                            showingUnpairConfirmation = true
                        }
                    }

                    Section {
                        TextField("Relay URL (optional)", text: notificationRelayURLBinding, prompt: Text(""))
                            .remoteInputPrompt("Relay URL (optional)", isEmpty: notificationManager.notificationRelayURL.isEmpty)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                        Button("Enable attention notifications") { model.enableNotifications() }
                        LabeledContent("Status", value: notificationManager.notificationStatus)
                    } header: {
                        Text("Notifications")
                    } footer: {
                        Text("The relay receives only encrypted notification bytes and routing metadata. Leave the URL blank when no relay is configured.")
                    }

                    if let diagnostics = connectionSupervisor.diagnostics {
                        Section("Diagnostics") {
                            LabeledContent("Connection", value: connectionSupervisor.lastConnectionEvent)
                            LabeledContent("Transport", value: connectionSupervisor.transportStatus)
                            if connectionSupervisor.transportStatus == "Iroh" {
                                LabeledContent("Iroh path", value: connectionSupervisor.irohPathStatus)
                            }
                            LabeledContent("Network", value: connectionSupervisor.networkStatus)
                            LabeledContent(
                                "Last snapshot",
                                value: diagnostics.lastSnapshotAt.map { Self.dateFormatter.string(from: $0) } ?? "Never"
                            )
                            if let error = diagnostics.notificationLastError {
                                Text(error).font(.caption).foregroundStyle(Color.remoteFailure)
                            }
                            Button("Refresh diagnostics") { model.refreshDiagnostics() }
                        }
                    }
                } else {
                    Section {
                        Button { model.beginPairing() } label: {
                            Label("Pair with Mac", systemImage: "qrcode.viewfinder")
                        }
                    } footer: {
                        Text("Scan the pairing code shown in RepoPrompt Settings on your Mac.")
                    }
                }

                Section {
                    if let entry = connectionSupervisor.reconnectHistory.last {
                        LabeledContent("Last attempt", value: entry.startedAt, format: .dateTime.hour().minute().second())
                        if let reason = entry.reason {
                            LabeledContent("Outcome", value: reason.rawValue.replacingOccurrences(of: "_", with: " ").capitalized)
                        } else {
                            LabeledContent("Outcome", value: "Connected")
                        }
                        if let report = RemoteReconnectDiagnostics.report(connectionSupervisor.reconnectHistory) {
                            ShareLink(item: report) {
                                Label("Share connection diagnostics", systemImage: "square.and.arrow.up")
                            }
                        }
                    } else {
                        Text("No reconnect attempts recorded yet.")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Connection diagnostics")
                } footer: {
                    Text("The last 30 attempts are stored on this device, including when offline.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Unpair this device?",
                isPresented: $showingUnpairConfirmation,
                titleVisibility: .visible
            ) {
                Button("Unpair", role: .destructive) {
                    dismiss()
                    model.unpair()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You will need to scan a new pairing code on your Mac to reconnect.")
            }
            .onAppear {
                model.isSettingsPresented = true
                if pairingCoordinator.isPaired {
                    model.refreshDiagnosticsIfSettingsOpen()
                }
            }
            .onDisappear {
                model.isSettingsPresented = false
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()
}

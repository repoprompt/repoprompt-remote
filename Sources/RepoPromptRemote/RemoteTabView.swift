import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteTabView: View {
    var body: some View {
        RemoteMobileShell()
    }
}

struct RemoteErrorBanner: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.remoteFailure)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 4, y: 2)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

struct PermissionsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: RemoteAppModel
    @AppStorage(RemoteAppearance.storageKey) private var appearance = RemoteAppearance.system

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

                if model.isPaired {
                    Section {
                        LabeledContent(
                            "Desktop authority",
                            value: model.snapshot.map {
                                RemoteAppModel.Authority($0.authorization.defaultLevel).rawValue.capitalized
                            } ?? "Unknown"
                        )
                    } footer: {
                        Text("Your Mac enforces authorization for every command. Only your Mac can change this level.")
                    }

                    Section("Pairing") {
                        LabeledContent(
                            "Status",
                            value: model.connectionStatusLabel
                        )
                        if model.connectionState != .connected {
                            Button("Reconnect") { model.retryConnection() }
                        }
                        Button("Unpair", role: .destructive) { model.unpair() }
                    }

                    Section {
                        TextField("Relay URL (optional)", text: $model.notificationRelayURL, prompt: Text(""))
                            .remoteInputPrompt("Relay URL (optional)", isEmpty: model.notificationRelayURL.isEmpty)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                        Button("Enable attention notifications") { model.enableNotifications() }
                        LabeledContent("Status", value: model.notificationStatus)
                    } header: {
                        Text("Notifications")
                    } footer: {
                        Text("The relay receives only encrypted notification bytes and routing metadata. Leave the URL blank when no relay is configured.")
                    }

                    if let diagnostics = model.diagnostics {
                        Section("Diagnostics") {
                            LabeledContent("Connection", value: model.lastConnectionEvent)
                            LabeledContent("Transport", value: model.transportStatus)
                            if model.transportStatus == "Iroh" {
                                LabeledContent("Iroh path", value: model.irohPathStatus)
                            }
                            LabeledContent("Network", value: model.networkStatus)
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
                    if let entry = model.reconnectHistory.last {
                        LabeledContent("Last attempt", value: entry.startedAt, format: .dateTime.hour().minute().second())
                        if let reason = entry.reason {
                            LabeledContent("Outcome", value: reason.rawValue.replacingOccurrences(of: "_", with: " ").capitalized)
                        } else {
                            LabeledContent("Outcome", value: "Connected")
                        }
                        if let report = RemoteReconnectDiagnostics.report(model.reconnectHistory) {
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
            .task {
                if model.isPaired { model.refreshDiagnostics() }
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

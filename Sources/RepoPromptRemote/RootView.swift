import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: RemoteAppModel

    var body: some View {
        Group {
            if model.isPaired {
                RemoteTabView()
            } else {
                PairingView()
            }
        }
        .font(.footnote)
        .tint(Color.remoteWarmOrange)
        .sheet(isPresented: $model.showingPairing, onDismiss: {
            model.cancelPairing()
        }) {
            PairingScannerScreen()
                .environmentObject(model)
        }
    }
}

struct PairingView: View {
    @EnvironmentObject private var model: RemoteAppModel
    @State private var showingResetConfirmation = false

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let wide = geometry.size.width >= 840 && geometry.size.width > geometry.size.height
                    && !typeSize.isAccessibilitySize
                let layout = wide ? AnyLayout(HStackLayout(spacing: 20)) : AnyLayout(VStackLayout(spacing: 12))
                ScrollView {
                    layout {
                        introduction
                            .frame(maxWidth: wide ? 360 : 460)
                        pairingSteps
                            .frame(maxWidth: 460)
                    }
                    .font(.footnote)
                    .padding(12)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .confirmationDialog("Reset pairing on this device?", isPresented: $showingResetConfirmation) {
                Button("Reset local pairing", role: .destructive) {
                    if model.pairingStorageUnavailable {
                        model.resetPairingStorage()
                    } else {
                        model.resetPendingConfirmation()
                    }
                }
            } message: {
                Text("Check Mac Settings first. If the Mac already lists this device as paired, unpair it there before generating another code.")
            }
        }
    }

    private var introduction: some View {
        VStack(spacing: 12) {
            Image("RemoteWelcomeIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.22), radius: 12, y: 6)

            VStack(spacing: 5) {
                Text("RepoPrompt Remote")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("Pair with your Mac to supervise and control RepoPrompt agents.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var pairingSteps: some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                PairingStep(number: "1", title: "Show the pairing code", detail: "In RepoPrompt on your Mac, open Settings → Remote and enable pairing.")
                PairingStep(number: "2", title: "Scan the code", detail: "Point your camera at the code shown on your Mac.")
                PairingStep(number: "3", title: "Use your Mac remotely", detail: "Your Mac remains in control while you supervise its projects and agents.")
            }
            .padding(9)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))

            if let issue = model.connectionIssue {
                RemoteErrorBanner(message: issue)
            }

            if model.pairingStorageUnavailable {
                Button("Retry Keychain") { model.retryConnection() }
                    .buttonStyle(.borderedProminent)
                Button("Reset local pairing", role: .destructive) { showingResetConfirmation = true }
            } else if model.hasPendingPairing {
                VStack(spacing: 6) {
                    if let progress = model.pairingProgress {
                        ProgressView(progress)
                    } else if model.isRecovering {
                        ProgressView("Retrying pairing…")
                    }
                    if model.connectionIssue != nil {
                        Button("Retry pairing") { model.retryConnection() }
                            .buttonStyle(.borderedProminent)
                    }
                    if model.canCancelPendingPairing {
                        Button("Scan another code") {
                            model.cancelPendingPairing()
                            model.beginPairing()
                        }
                    } else if model.connectionIssue != nil, model.canResetPendingConfirmation {
                        Button("Reset local pairing", role: .destructive) {
                            showingResetConfirmation = true
                        }
                    }
                }
            } else {
                Button {
                    model.beginPairing()
                } label: {
                    Label("Pair with Mac", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }
        }
    }
}

private struct PairingStep: View {
    let number: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text(number)
                .font(.caption.bold())
                .foregroundStyle(.black)
                .frame(width: 19, height: 19)
                .background(Color.remoteOrangeFill, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.footnote.bold())
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PairingScannerScreen: View {
    @EnvironmentObject private var model: RemoteAppModel
    @Environment(\.dismiss) private var dismiss
#if DEBUG
    @State private var manualPairingValue = ""
#endif

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                PairingScannerView(
                    onCode: { model.handleQRCode($0) },
                    onFailure: { model.presentError($0) }
                )
                .id(model.scannerGeneration)
                .ignoresSafeArea()

                VStack(spacing: 5) {
                    Text("Scan the pairing code shown in RepoPrompt Settings → Remote.")
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
#if DEBUG
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Debug pairing")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack {
                            SecureField("Paste rpremote:// pairing link", text: $manualPairingValue)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .privacySensitive()
                                .onSubmit(submitManualPairing)
                            Button("Pair", action: submitManualPairing)
                                .disabled(manualPairingValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
#endif
                }
                .font(.footnote)
                .padding(9)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let error = model.transientError {
                    RemoteErrorBanner(message: error)
                        .padding(.top, 5)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 5)
                }
            }
            .navigationTitle("Pair with Mac")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.cancelPairing()
                        dismiss()
                    }
                }
            }
        }
    }

#if DEBUG
    private func submitManualPairing() {
        let value = manualPairingValue
        manualPairingValue = ""
        model.handleQRCode(value)
    }
#endif
}

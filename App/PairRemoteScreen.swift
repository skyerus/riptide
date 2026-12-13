import RiptideCore
import SwiftUI
import UIKit

private enum PairTransport: String, CaseIterable, Identifiable {
    case wssMux = "WSS (Device Key)"
    case webSocket = "WebSocket"

    var id: Self { self }

    static func preferred(for kind: RemoteKind) -> Self {
        kind == .hermes || kind == .openClaw ? .wssMux : .webSocket
    }
}

struct PairRemoteScreen: View {
    let store: RemoteStore
    @Environment(\.dismiss) private var dismiss
    @State private var kind: RemoteKind
    @State private var transport: PairTransport
    @State private var name = ""
    @State private var address = ""
    @State private var workspace = ""
    @State private var mainID = ""
    @State private var token = ""
    @State private var deviceIdentity = SSHDeviceIdentity()
    @State private var copiedKey = false
    @State private var failure: String?
    @State private var pairing: Task<Void, Never>?

    init(store: RemoteStore, initialKind: RemoteKind? = nil) {
        self.store = store
        _kind = State(initialValue: initialKind ?? .hermes)
        _transport = State(initialValue: PairTransport.preferred(for: initialKind ?? .hermes))
    }

    private var usesDeviceKey: Bool { transport == .wssMux }

    var body: some View {
        NavigationStack {
            Form {
                credentials
                if let failure {
                    Text(failure)
                        .foregroundStyle(ChatTheme.warning)
                        .accessibilityIdentifier("pair-error")
                }
            }
            .disabled(pairing != nil)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .moonpoolList()
            .navigationTitle("Pair remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { pairing?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(pairing == nil ? "Pair" : "Connecting…") { pair() }
                        .disabled(pairing != nil)
                        .accessibilityIdentifier("pair-submit")
                }
            }
            .onDisappear { pairing?.cancel() }
        }
    }

    @ViewBuilder
    private var credentials: some View {
        Section("Agent") {
            Picker("Backend", selection: $kind) {
                ForEach(RemoteKind.allCases) { kind in
                    Text(kind.name).tag(kind)
                }
            }
            .onChange(of: kind) { _, kind in
                transport = .preferred(for: kind)
                failure = nil
            }
            TextField("Name", text: $name)
                .accessibilityIdentifier("pair-name")
            Picker("Connection", selection: $transport) {
                ForEach(PairTransport.allCases) { option in Text(option.rawValue).tag(option) }
            }
            .accessibilityIdentifier("pair-transport")
        }
        Section {
            TextField(usesDeviceKey ? "wss://host.example/mux" : "wss://host.example/agent", text: $address)
                .keyboardType(.URL)
                .accessibilityIdentifier("pair-address")
            TextField("Absolute workspace path", text: $workspace)
                .accessibilityIdentifier("pair-workspace")
            TextField("Existing main chat ID", text: $mainID)
                .accessibilityIdentifier("pair-main-id")
            if usesDeviceKey {
                Button(copiedKey ? "Device public key copied" : "Copy device public key", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = deviceIdentity.publicKey
                    copiedKey = true
                }
                .accessibilityIdentifier("pair-ssh-public-key")
            } else {
                SecureField("Host pairing token", text: $token)
                    .privacySensitive()
                    .accessibilityIdentifier("pair-token")
            }
        } header: {
            Text(usesDeviceKey ? "Multiplexed WSS endpoint" : "Private ACP endpoint")
        } footer: {
            if usesDeviceKey {
                Text("Authorize this Ed25519 device key on your Riptide daemon host. All chats, alerts, terminal, and browser channels multiplex over TLS on port 443 with no SSH required. Your private key stays in Keychain.")
            } else {
                Text("Use a TLS endpoint you control over your private network. The host token goes in this device’s Keychain; it isn’t a model API key.")
            }
        }
    }

    private func pair() {
        guard pairing == nil else { return }
        failure = nil
        let secret = usesDeviceKey ? deviceIdentity.privateCredential : token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let profile = RemoteProfile(kind: kind, name: name.isEmpty ? kind.name : name, address: address,
                                          workspace: workspace, mainSessionID: mainID,
                                          wsMuxURL: usesDeviceKey ? address : nil),
              usesDeviceKey || RemoteProfile.validBearer(secret) else { failure = PairingFailure.invalid.localizedDescription; return }
        pairing = Task {
            defer { pairing = nil }
            do {
                try await store.pair(profile, credential: secret)
                token = ""
                dismiss()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

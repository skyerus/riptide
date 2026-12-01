import RiptideCore
import SwiftUI
import UIKit

private enum PairTransport: String, CaseIterable, Identifiable {
    case webSocket = "WebSocket"
    case ssh = "SSH"

    var id: Self { self }

    static func preferred(for kind: RemoteKind) -> Self {
        kind == .hermes || kind == .openClaw ? .ssh : .webSocket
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
    @State private var sshFingerprint = ""
    @State private var sshIdentity = SSHDeviceIdentity()
    @State private var copiedKey = false
    @State private var failure: String?
    @State private var pairing: Task<Void, Never>?
    @State private var projectPairing: ProjectPairingChoice?
    @State private var showLegacyPath = false
    @State private var legacyNotice = false
    @State private var codeInput: CodexPairingCodeInput?
    @State private var importedCode = false
    @State private var invitation: PendingInvitation?

    private struct PendingInvitation {
        let redemption: CodexPairingRedemption
        var isRedeemed = false
    }

    private struct ProjectPairingChoice {
        let host: CodexRemoteHost
        let projects: [CodexProject]
    }

    init(store: RemoteStore, initialKind: RemoteKind? = nil) {
        self.store = store
        _kind = State(initialValue: initialKind ?? .codex)
        _transport = State(initialValue: PairTransport.preferred(for: initialKind ?? .codex))
    }

    private var usesACP: Bool { kind.chatProtocol == .acpV1 }
    private var usesCodexSSH: Bool { kind == .codex && invitation != nil && !sshFingerprint.isEmpty }
    private var usesSSH: Bool { (usesACP && transport == .ssh) || usesCodexSSH }

    var body: some View {
        NavigationStack {
            Form {
                if let projectPairing {
                    projectChoices(projectPairing)
                } else {
                    credentials
                }
                if let failure {
                    Text(failure)
                        .foregroundStyle(ChatTheme.warning)
                        .accessibilityIdentifier("pair-error")
                }
            }
            .disabled(pairing != nil)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle(projectPairing == nil ? "Pair remote" : "Choose a project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { pairing?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if projectPairing == nil {
                        Button(pairing == nil ? (usesACP || showLegacyPath ? "Pair" : "Continue") : "Connecting…") { pair() }
                            .disabled(pairing != nil)
                            .accessibilityIdentifier("pair-submit")
                    }
                }
            }
            .sheet(item: $codeInput) { input in
                CodexPairingCodeSheet(input: input, onImport: importCode)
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
                if importedCode {
                    address = ""
                    name = ""
                    token = ""
                    importedCode = false
                    invitation = nil
                    sshFingerprint = ""
                }
                showLegacyPath = false
                legacyNotice = false
                failure = nil
            }
            TextField(usesACP || showLegacyPath ? "Name" : "Host name", text: $name)
                .accessibilityIdentifier("pair-name")
            if usesACP {
                Picker("Connection", selection: $transport) {
                    ForEach(PairTransport.allCases) { option in Text(option.rawValue).tag(option) }
                }
                .accessibilityIdentifier("pair-transport")
            }
        }
        if kind == .codex {
            Section {
                if CodexPairingCodeInput.supportsCamera {
                    Button("Scan pairing code", systemImage: "qrcode.viewfinder") { codeInput = .scan }
                        .accessibilityIdentifier("pair-code-scan")
                }
                Button("Enter pairing code", systemImage: "keyboard") { codeInput = .enter }
                    .accessibilityIdentifier("pair-code-enter")
            } footer: {
                if importedCode {
                    Text(invitation == nil
                         ? "Pairing details imported. Review the host and continue."
                         : "Use this one-time code to pair this iPhone with the host below.")
                        .accessibilityIdentifier("pair-code-imported")
                }
            }
        }
        Section {
            if invitation != nil {
                LabeledContent("Host address", value: address)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Host address")
                    .accessibilityValue(address)
                    .accessibilityIdentifier("pair-invitation-address")
            } else {
                TextField(usesSSH ? "ssh://user@host.example" : "wss://host.example/agent", text: $address)
                    .keyboardType(.URL)
                    .accessibilityIdentifier("pair-address")
            }
            if usesACP || showLegacyPath {
                TextField("Absolute workspace path", text: $workspace)
                    .accessibilityIdentifier("pair-workspace")
            }
            if usesACP {
                TextField("Existing main chat ID", text: $mainID)
                    .accessibilityIdentifier("pair-main-id")
            }
            if usesSSH {
                if usesCodexSSH {
                    LabeledContent("SSH host fingerprint", value: sshFingerprint)
                        .accessibilityIdentifier("pair-codex-ssh-fingerprint")
                } else {
                    TextField("SSH host fingerprint (SHA256:…)", text: $sshFingerprint)
                        .accessibilityIdentifier("pair-ssh-fingerprint")
                }
                Button(copiedKey ? "Public key copied" : "Copy SSH public key", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = sshIdentity.publicKey
                    copiedKey = true
                }
                .accessibilityIdentifier("pair-ssh-public-key")
            } else if invitation == nil {
                SecureField("Host pairing token", text: $token)
                    .privacySensitive()
                    .accessibilityIdentifier("pair-token")
            }
        } header: {
            Text(usesCodexSSH ? "Codex over SSH" : usesSSH ? "ACP over SSH" : usesACP ? "Private ACP endpoint" : "Private App Server endpoint")
        } footer: {
            if usesCodexSSH {
                Text("Copy this iPhone’s public key and authorize it on the VPS before continuing. The private key stays on this iPhone.")
            } else if usesSSH {
                Text("On the server, authorize this public key for a forced ACP command. Verify the server’s host fingerprint separately. Your device key stays in Keychain.")
            } else if invitation == nil {
                Text("Use a TLS endpoint you control over your private network. The host token goes in this device’s Keychain; it isn’t a model API key.")
            }
        }
        if !usesACP {
            Section {
                Button(showLegacyPath ? "Choose a Codex project instead" : "Pair a workspace path instead") {
                    showLegacyPath.toggle()
                    legacyNotice = false
                    failure = nil
                }
            } footer: {
                if legacyNotice { Text("This App Server can pair by workspace path. Update Codex on the host to browse its projects.") }
            }
        }
    }

    @ViewBuilder
    private func projectChoices(_ choice: ProjectPairingChoice) -> some View {
        Section {
            ForEach(choice.projects) { project in
                Button { finishProjectPairing(choice, project: project) } label: { CodexProjectRow(project: project) }
                    .accessibilityIdentifier("pair-project-\(project.id)")
            }
            if choice.projects.isEmpty {
                Text("There are no projects on this host yet.").foregroundStyle(.secondary)
            }
        } header: { Text(choice.host.name) }
        Section {
            Button("Pair host", systemImage: "desktopcomputer") { finishProjectPairing(choice, project: nil) }
                .accessibilityIdentifier("pair-project-host-only")
            Button("Pair a workspace path instead", systemImage: "folder") {
                projectPairing = nil
                showLegacyPath = true
                failure = nil
            }
        }
    }

    private func importCode(_ code: CodexPairingCode) {
        switch code.credential {
        case .legacyBearer(let bearer):
            invitation = nil
            token = bearer
        case .invitation:
            if invitation?.redemption.matches(code) != true {
                guard let redemption = CodexPairingRedemption(code: code) else {
                    failure = "Couldn’t prepare a credential for this iPhone. Enter the pairing code again."
                    return
                }
                invitation = PendingInvitation(redemption: redemption)
            }
            token = ""
        }
        address = code.address
        sshFingerprint = code.sshHostFingerprint ?? ""
        name = code.name ?? ""
        importedCode = true
        failure = nil
    }

    private var credential: String {
        if let invitation { return invitation.redemption.connectionCredential(using: sshIdentity) }
        if usesSSH { return sshIdentity.privateCredential }
        return token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finishProjectPairing(_ choice: ProjectPairingChoice, project: CodexProject?) {
        do {
            try store.pairCodexHost(choice.host, credential: credential, project: project)
            finishPairing()
        } catch { failure = error.localizedDescription }
    }

    private func finishPairing() {
        token = ""
        invitation = nil
        dismiss()
    }

    private func redeemInvitation() async throws {
        if let invitation, !invitation.isRedeemed {
            try await invitation.redemption.redeem(deviceName: UIDevice.current.model, sshIdentity: sshIdentity)
            try Task.checkCancellation()
            self.invitation?.isRedeemed = true
        }
    }

    private func pair() {
        guard pairing == nil else { return }
        failure = nil
        let secret = credential
        if !usesACP && !showLegacyPath {
            discoverProjects(credential: secret)
            return
        }
        guard let profile = RemoteProfile(kind: kind, name: name.isEmpty ? kind.name : name, address: address,
                                          workspace: workspace, mainSessionID: mainID,
                                          sshHostFingerprint: usesSSH ? sshFingerprint : nil),
              usesSSH || RemoteProfile.validBearer(secret) else { failure = PairingFailure.invalid.localizedDescription; return }
        pairing = Task {
            defer { pairing = nil }
            do {
                try await redeemInvitation()
                try await store.pair(profile, credential: secret)
                finishPairing()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private func discoverProjects(credential: String) {
        let hostName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Codex" : name
        let fingerprint = usesCodexSSH ? sshFingerprint : nil
        guard let name = CodexProject.validName(hostName),
              let endpoint = store.projectEndpoint(address: address, bearer: credential, sshHostFingerprint: fingerprint) else {
            failure = "Enter a secure Codex endpoint and its pairing token."
            return
        }
        let address = address
        pairing = Task {
            defer { pairing = nil }
            do {
                try await redeemInvitation()
                let catalog = try await endpoint.catalog()
                try Task.checkCancellation()
                guard let host = CodexRemoteHost(name: name, address: address, accountFingerprint: catalog.accountFingerprint,
                                                 sshHostFingerprint: fingerprint) else {
                    throw PairingFailure.invalid
                }
                projectPairing = ProjectPairingChoice(host: host, projects: catalog.projects)
            } catch CodexLiveError.projectCatalogUnavailable {
                guard !Task.isCancelled else { return }
                showLegacyPath = true
                legacyNotice = true
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

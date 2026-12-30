import RiptideCore
import SwiftUI
#if canImport(UIKit)
import UIKit
import UniformTypeIdentifiers
#endif

/// Native iOS sheet for setting up ANY Agent Signet integration (OAuth app credentials + PKCE sign-in,
/// API key / Bearer token, or custom endpoint) directly from Riptide with zero host-side steps.
struct SignetIntegrationSetupSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case oauth = "OAuth"
        case token = "API Key / Token"
        var id: String { rawValue }
    }

    let item: SignetCatalogItem
    let model: AgentChatModel
    let initialInstanceID: String
    let initialLabel: String
    let initialScopes: String?
    let initialOAuthClientKey: String?
    let isReconnecting: Bool
    let redirectURI: String
    let onConnected: (SignetOAuthCompletion) -> Void

    @Environment(\.dismiss) private var dismiss
    @Namespace private var modeNamespace
    @State private var mode: Mode
    @State private var instanceID: String
    @State private var label: String
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var selectedOAuthClientKey: String
    @State private var editingOAuthCreds: Bool
    @State private var tokenValue = ""
    @State private var serverURL: String
    @State private var busy = false
    @State private var copiedRedirect = false
    @State private var errorMessage: String?

    init(
        item: SignetCatalogItem,
        model: AgentChatModel,
        initialInstanceID: String = "personal",
        initialLabel: String = "",
        initialScopes: String? = nil,
        initialOAuthClientKey: String? = nil,
        isReconnecting: Bool = false,
        redirectURI: String = SignetOAuthStart.defaultRedirectURI,
        onConnected: @escaping (SignetOAuthCompletion) -> Void
    ) {
        self.item = item
        self.model = model
        self.initialInstanceID = initialInstanceID
        self.initialLabel = initialLabel
        self.initialScopes = initialScopes
        self.initialOAuthClientKey = initialOAuthClientKey
        self.isReconnecting = isReconnecting
        self.redirectURI = redirectURI
        self.onConnected = onConnected
        let normalizedInitial = initialInstanceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchedClient = item.preferredOAuthClient(
            clientKey: initialOAuthClientKey,
            instanceID: initialInstanceID
        )
        let resolvedInstance = normalizedInitial.isEmpty
            ? (matchedClient?.instanceHint.isEmpty == false ? matchedClient!.instanceHint : "personal")
            : initialInstanceID
        _mode = State(initialValue: item.supportsOAuth ? .oauth : .token)
        _instanceID = State(initialValue: resolvedInstance)
        _label = State(initialValue: initialLabel)
        _selectedOAuthClientKey = State(initialValue: matchedClient?.id ?? "")
        _editingOAuthCreds = State(initialValue: !item.oauthConfigured)
        _serverURL = State(initialValue: item.defaultURL)
    }

    private var selectedOAuthClient: SignetOAuthClientChoice? {
        item.availableClients.first { $0.id == selectedOAuthClientKey } ?? item.availableClients.first
    }

    private var needsURLInTokenMode: Bool {
        item.defaultURL.isEmpty && item.defaultTransport != "stdio"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(ChatTheme.sidebarAccent.opacity(0.14))
                                .frame(width: 38, height: 38)
                            Image(systemName: SignetConnectCard.symbolName(for: item.id))
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(ChatTheme.sidebarAccent)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.headline)
                                .foregroundStyle(ChatTheme.ink)
                            if !item.description.isEmpty {
                                Text(item.description)
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(ChatTheme.surface)

                    if item.supportsOAuth && item.supportsToken {
                        SignetUnderlineTabBar(
                            tabs: Mode.allCases,
                            selection: $mode,
                            namespace: modeNamespace,
                            idPrefix: "signet-setup-mode",
                            background: .clear,
                            showBottomDivider: false
                        )
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(ChatTheme.surface)
                    }
                }

                Section {
                    HStack {
                        Text("Account name")
                            .foregroundStyle(ChatTheme.muted)
                        TextField("personal", text: $instanceID)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundStyle(ChatTheme.ink)
                            .accessibilityIdentifier("signet-setup-instance")
                    }
                    .listRowBackground(ChatTheme.surface)

                    HStack {
                        Text("Label")
                            .foregroundStyle(ChatTheme.muted)
                        TextField("Optional (e.g. Work)", text: $label)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(ChatTheme.ink)
                            .accessibilityIdentifier("signet-setup-label")
                    }
                    .listRowBackground(ChatTheme.surface)
                } header: {
                    Text("Account")
                        .textCase(nil)
                        .foregroundStyle(ChatTheme.muted)
                }

                if mode == .oauth && item.supportsOAuth {
                    oauthSection
                } else {
                    tokenSection
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.warning)
                            .listRowBackground(ChatTheme.surface)
                    }
                }

                Section {
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy {
                                ProgressView()
                                    .tint(ChatTheme.background)
                                    .controlSize(.small)
                            } else {
                                Image(systemName: isReconnecting && mode == .oauth && item.supportsOAuth ? "arrow.clockwise" : "lock.shield.fill")
                                    .font(.subheadline.weight(.semibold))
                            }
                            Text(primaryButtonTitle)
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(ChatTheme.background)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(canSubmit ? ChatTheme.sidebarAccent : ChatTheme.sidebarAccent.opacity(0.45))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit || busy)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("signet-setup-submit")
                } footer: {
                    Text("Credentials are encrypted inside Agent Signet’s Vault. Agents call guarded MCP tools without ever seeing raw secrets.")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                }
            }
            .scrollContentBackground(.hidden)
            .background(ChatTheme.background)
            .navigationTitle(isReconnecting ? "Reconnect \(item.name)" : "Set up \(item.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var oauthSection: some View {
        Section {
            if item.oauthConfigured && !editingOAuthCreds {
                if item.availableClients.count > 1 {
                    Picker("OAuth app", selection: $selectedOAuthClientKey) {
                        ForEach(item.availableClients) { choice in
                            Text(choice.label).tag(choice.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .foregroundStyle(ChatTheme.ink)
                    .tint(ChatTheme.sidebarAccent)
                    .listRowBackground(ChatTheme.surface)
                    .accessibilityIdentifier("signet-setup-oauth-client-picker")
                    .onChange(of: selectedOAuthClientKey) { oldKey, newKey in
                        guard !isReconnecting else { return }
                        let oldHint = item.availableClients.first { $0.id == oldKey }?.instanceHint.lowercased() ?? ""
                        let newHint = item.availableClients.first { $0.id == newKey }?.instanceHint ?? ""
                        let current = instanceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !newHint.isEmpty,
                           current.isEmpty || current == "personal" || current == oldHint || current == initialInstanceID.lowercased() {
                            instanceID = newHint
                        }
                    }

                    HStack {
                        if let preview = selectedOAuthClient?.clientIDPreview, !preview.isEmpty {
                            Text(preview)
                                .font(.caption.monospaced())
                                .foregroundStyle(ChatTheme.muted)
                                .lineLimit(1)
                        } else {
                            Label("Saved OAuth app", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(ChatTheme.sidebarAccent)
                                .font(.caption.weight(.medium))
                        }
                        Spacer()
                        Button("Use another app") {
                            editingOAuthCreds = true
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.muted)
                    }
                    .listRowBackground(ChatTheme.surface)
                } else {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("OAuth app ready", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(ChatTheme.sidebarAccent)
                                .font(.subheadline.weight(.medium))
                            if let single = selectedOAuthClient, !single.label.isEmpty {
                                Text(single.label)
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted)
                            }
                        }
                        Spacer()
                        Button("Edit app") {
                            editingOAuthCreds = true
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.muted)
                    }
                    .listRowBackground(ChatTheme.surface)
                }
            } else {
                if item.oauthConfigured {
                    HStack {
                        Text("Custom OAuth credentials")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                        Spacer()
                        Button("Use saved app") {
                            editingOAuthCreds = false
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ChatTheme.sidebarAccent)
                    }
                    .listRowBackground(ChatTheme.surface)
                }

                TextField("OAuth Client ID", text: $clientID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(ChatTheme.ink)
                    .listRowBackground(ChatTheme.surface)
                    .accessibilityIdentifier("signet-setup-client-id")

                SecureField("Client Secret (optional for PKCE)", text: $clientSecret)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(ChatTheme.ink)
                    .listRowBackground(ChatTheme.surface)
                    .accessibilityIdentifier("signet-setup-client-secret")

                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = redirectURI
                    #endif
                    copiedRedirect = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Redirect URI")
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                            Text(redirectURI)
                                .font(.caption.monospaced())
                                .foregroundStyle(ChatTheme.ink)
                        }
                        Spacer()
                        Image(systemName: copiedRedirect ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(ChatTheme.sidebarAccent)
                    }
                }
                .listRowBackground(ChatTheme.surface)
            }
        } header: {
            Text("OAuth App")
                .textCase(nil)
                .foregroundStyle(ChatTheme.muted)
        } footer: {
            if editingOAuthCreds {
                Text("Add the redirect URI above to your \(item.name) OAuth app once, then enter its Client ID here.")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            }
        }
    }

    @ViewBuilder
    private var tokenSection: some View {
        Section {
            SecureField(item.tokenLabel, text: $tokenValue)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(ChatTheme.ink)
                .listRowBackground(ChatTheme.surface)
                .accessibilityIdentifier("signet-setup-token")

            if needsURLInTokenMode {
                TextField("MCP Server URL (https://…)", text: $serverURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .foregroundStyle(ChatTheme.ink)
                    .listRowBackground(ChatTheme.surface)
                    .accessibilityIdentifier("signet-setup-url")
            }
        } header: {
            Text(item.tokenLabel)
                .textCase(nil)
                .foregroundStyle(ChatTheme.muted)
        }
    }

    private var primaryButtonTitle: String {
        if busy { return isReconnecting ? "Reconnecting…" : "Saving to Agent Signet…" }
        if mode == .oauth && item.supportsOAuth {
            if isReconnecting {
                return editingOAuthCreds ? "Save & Reconnect \(item.name)" : "Reconnect \(item.name)"
            }
            return editingOAuthCreds ? "Save & Sign in with \(item.name)" : "Sign in with \(item.name)"
        }
        return "Save to Signet Vault"
    }

    private var canSubmit: Bool {
        let cleanInstance = instanceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanInstance.isEmpty else { return false }
        if mode == .oauth && item.supportsOAuth {
            if editingOAuthCreds {
                return !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return true
        }
        let hasToken = !tokenValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if needsURLInTokenMode {
            let cleanURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            return hasToken && (cleanURL.hasPrefix("https://") || cleanURL.hasPrefix("http://"))
        }
        return hasToken
    }

    private func submit() async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        let cleanInstance = instanceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            if mode == .oauth && item.supportsOAuth {
                if editingOAuthCreds {
                    try await model.saveSignetOAuthClient(
                        integrationID: item.id,
                        clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines),
                        clientSecret: clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                }
                let started = try await model.startSignetOAuth(
                    integrationID: item.id,
                    instanceID: cleanInstance,
                    label: cleanLabel.isEmpty ? nil : cleanLabel,
                    scopes: initialScopes,
                    oauthClientKey: editingOAuthCreds ? nil : (selectedOAuthClientKey.isEmpty ? nil : selectedOAuthClientKey)
                )
                let (state, code) = try await SignetOAuthSessionRunner.authorize(started)
                let done = try await model.completeSignetOAuth(state: state, code: code)
                onConnected(done)
                dismiss()
            } else {
                let authType = item.authType == "oauth2" ? "bearer" : item.authType
                let done = try await model.connectSignetDirect(
                    integrationID: item.id,
                    instanceID: cleanInstance,
                    label: cleanLabel,
                    authType: authType,
                    token: tokenValue.trimmingCharacters(in: .whitespacesAndNewlines),
                    url: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                onConnected(done)
                dismiss()
            }
        } catch SignetOAuthError.cancelled {
            // User dismissed the system OAuth sheet cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Native iOS sheet for registering any arbitrary remote HTTP MCP server into Agent Signet Vault.
struct SignetCustomMCPSheet: View {
    let model: AgentChatModel
    let onConnected: (SignetOAuthCompletion) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var integrationID = ""
    @State private var instanceID = "personal"
    @State private var label = ""
    @State private var serverURL = ""
    @State private var authType = "bearer"
    @State private var tokenValue = ""
    @State private var busy = false
    @State private var errorMessage: String?

    private var canSubmit: Bool {
        let id = integrationID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let url = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SignetConnectBlock.isValidIdentifier(id),
              url.hasPrefix("https://") || url.hasPrefix("http://") else { return false }
        if authType != "none" {
            return !tokenValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Integration ID (e.g. stripe)", text: $integrationID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(ChatTheme.ink)
                        .listRowBackground(ChatTheme.surface)
                        .accessibilityIdentifier("signet-custom-id")

                    TextField("Account name (e.g. personal)", text: $instanceID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(ChatTheme.ink)
                        .listRowBackground(ChatTheme.surface)

                    TextField("Display label (optional)", text: $label)
                        .foregroundStyle(ChatTheme.ink)
                        .listRowBackground(ChatTheme.surface)
                } header: {
                    Text("MCP Server")
                        .textCase(nil)
                        .foregroundStyle(ChatTheme.muted)
                }

                Section {
                    TextField("https://mcp.example.com/v1", text: $serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .foregroundStyle(ChatTheme.ink)
                        .listRowBackground(ChatTheme.surface)
                        .accessibilityIdentifier("signet-custom-url")

                    Picker("Authentication", selection: $authType) {
                        Text("Bearer Token").tag("bearer")
                        Text("API Key").tag("api_key")
                        Text("None").tag("none")
                    }
                    .listRowBackground(ChatTheme.surface)

                    if authType != "none" {
                        SecureField(authType == "api_key" ? "API Key" : "Bearer Token", text: $tokenValue)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundStyle(ChatTheme.ink)
                            .listRowBackground(ChatTheme.surface)
                            .accessibilityIdentifier("signet-custom-token")
                    }
                } header: {
                    Text("Endpoint & Credentials")
                        .textCase(nil)
                        .foregroundStyle(ChatTheme.muted)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(ChatTheme.warning)
                            .listRowBackground(ChatTheme.surface)
                    }
                }

                Section {
                    Button {
                        Task { await connect() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy {
                                ProgressView().tint(ChatTheme.background).controlSize(.small)
                            } else {
                                Image(systemName: "plus.circle.fill")
                            }
                            Text(busy ? "Connecting…" : "Connect MCP Server")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(ChatTheme.background)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(canSubmit ? ChatTheme.sidebarAccent : ChatTheme.sidebarAccent.opacity(0.45))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit || busy)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("signet-custom-submit")
                }
            }
            .scrollContentBackground(.hidden)
            .background(ChatTheme.background)
            .navigationTitle("Add Custom MCP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func connect() async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let done = try await model.connectSignetDirect(
                integrationID: integrationID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                instanceID: instanceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                label: label.trimmingCharacters(in: .whitespacesAndNewlines),
                authType: authType,
                token: tokenValue.trimmingCharacters(in: .whitespacesAndNewlines),
                url: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            onConnected(done)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Native iOS detail view for toggling an Agent Signet agent's MCP upstream permissions.
struct SignetAgentDetailScreen: View {
    let initialAgent: SignetAgentRecord
    let upstreams: [SignetConnectedInstance]
    let initialOverview: SignetOverview?
    let model: AgentChatModel
    let onUpdated: (SignetAgentRecord) -> Void

    @State private var agent: SignetAgentRecord
    @State private var overview: SignetOverview?
    @State private var editingMandate: SignetCronMandateRecord?
    @State private var showingNewMandate = false
    @State private var saving = false
    @State private var errorMessage: String?

    init(
        agent: SignetAgentRecord,
        upstreams: [SignetConnectedInstance],
        overview: SignetOverview? = nil,
        model: AgentChatModel,
        onUpdated: @escaping (SignetAgentRecord) -> Void
    ) {
        self.initialAgent = agent
        self.upstreams = upstreams
        self.initialOverview = overview
        self.model = model
        self.onUpdated = onUpdated
        _agent = State(initialValue: agent)
        _overview = State(initialValue: overview)
    }

    private var agentMandates: [SignetCronMandateRecord] {
        overview?.cronMandates(forAgentID: agent.id) ?? []
    }

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.warning)
                        .listRowBackground(ChatTheme.surface)
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { agent.hasWildcardAll },
                    set: { enabled in Task { await setWildcard(enabled) } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow all MCP accounts")
                            .foregroundStyle(ChatTheme.ink)
                        Text("Grants automatic access to current and future Vault accounts")
                            .font(.caption)
                            .foregroundStyle(ChatTheme.muted)
                    }
                }
                .tint(ChatTheme.sidebarAccent)
                .disabled(saving)
                .listRowBackground(ChatTheme.surface)
            } header: {
                Text("Access Scope")
                    .textCase(nil)
                    .foregroundStyle(ChatTheme.muted)
            }

            Section {
                if upstreams.isEmpty {
                    Text("Connect an MCP account first to assign access here.")
                        .font(.subheadline)
                        .foregroundStyle(ChatTheme.muted)
                        .listRowBackground(ChatTheme.surface)
                } else {
                    ForEach(upstreams) { up in
                        Toggle(isOn: Binding(
                            get: { agent.hasGrant(integration: up.integrationID, instance: up.instanceID) },
                            set: { enabled in Task { await toggleUpstream(up, enabled: enabled) } }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(up.label.isEmpty ? up.upstreamID : up.label)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(ChatTheme.ink)
                                Text(up.upstreamID)
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted)
                            }
                        }
                        .tint(ChatTheme.sidebarAccent)
                        .disabled(saving || agent.hasWildcardAll)
                        .listRowBackground(ChatTheme.surface)
                    }
                }
            } header: {
                Text("MCP Accounts")
                    .textCase(nil)
                    .foregroundStyle(ChatTheme.muted)
            }

            Section {
                ForEach(agentMandates) { mandate in
                    Button {
                        editingMandate = mandate
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: mandate.isActiveAndValid ? "checkmark.shield.fill" : "exclamationmark.shield")
                                .foregroundStyle(mandate.isActiveAndValid ? ChatTheme.sidebarAccent : ChatTheme.attention)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mandate.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(ChatTheme.ink)
                                Text("\(mandate.allowedTools.count) tools · max \(mandate.maxWritesPerRun)/run")
                                    .font(.caption)
                                    .foregroundStyle(ChatTheme.muted)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(ChatTheme.muted)
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(ChatTheme.surface)
                }

                Button {
                    showingNewMandate = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: SignetOwnerSigning.authSymbol)
                            .foregroundStyle(ChatTheme.sidebarAccent)
                        Text("Seal Cron Mandate")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(ChatTheme.sidebarAccent)
                    }
                }
                .listRowBackground(ChatTheme.surface)
                .accessibilityIdentifier("signet-agent-add-cron-mandate")
            } header: {
                Text("Standing Cron Mandates")
                    .textCase(nil)
                    .foregroundStyle(ChatTheme.muted)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .navigationTitle(agent.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingNewMandate) {
            SignetCronMandateEditorSheet(
                model: model,
                agents: overview?.agents ?? [agent],
                overview: overview,
                fixedAgentID: agent.id,
                onSaved: { _ in
                    Task { overview = try? await model.readSignetOverview() }
                    onUpdated(agent)
                }
            )
        }
        .sheet(item: $editingMandate) { mandate in
            SignetCronMandateEditorSheet(
                model: model,
                agents: overview?.agents ?? [agent],
                overview: overview,
                fixedAgentID: agent.id,
                existingMandate: mandate,
                onSaved: { _ in
                    Task { overview = try? await model.readSignetOverview() }
                    onUpdated(agent)
                },
                onDeleted: { _ in
                    Task { overview = try? await model.readSignetOverview() }
                    onUpdated(agent)
                }
            )
        }
    }

    private func setWildcard(_ enabled: Bool) async {
        let next: [SignetAgentGrant]
        if enabled {
            next = [SignetAgentGrant(integration: "*", instance: "*")]
        } else {
            next = upstreams.map { SignetAgentGrant(integration: $0.integrationID, instance: $0.instanceID) }
        }
        await saveGrants(next)
    }

    private func toggleUpstream(_ up: SignetConnectedInstance, enabled: Bool) async {
        var next = agent.grants.filter {
            !($0.integration == up.integrationID && ($0.instance == up.instanceID || $0.instance == "*"))
        }
        if enabled {
            next.append(SignetAgentGrant(integration: up.integrationID, instance: up.instanceID))
        }
        await saveGrants(next)
    }

    private func saveGrants(_ grants: [SignetAgentGrant]) async {
        saving = true
        errorMessage = nil
        defer { saving = false }
        do {
            let updated = try await SignetOwnerSigning.executeWithOwnerAuth(
                model: model,
                overview: overview,
                reason: "Update MCP grants for \(agent.name)"
            ) { challengeID, sigHex in
                try await model.updateSignetAgentGrants(
                    agentID: agent.id,
                    grants: grants,
                    ownerChallengeID: challengeID,
                    ownerSignatureHex: sigHex
                )
            }
            agent = updated
            onUpdated(updated)
        } catch SignetOwnerSigning.SigningError.cancelled {
            // Cancelled cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Native iOS sheet for creating a new Agent Signet agent and copying its one-time token.
struct SignetNewAgentSheet: View {
    let model: AgentChatModel
    var overview: SignetOverview? = nil
    let onCreated: (SignetAgentRecord) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var agentID = ""
    @State private var name = ""
    @State private var grantAll = true
    @State private var busy = false
    @State private var createdToken: String?
    @State private var copied = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if let createdToken {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Agent created", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundStyle(ChatTheme.sidebarAccent)
                            Text("Copy this token now — Agent Signet only displays it once.")
                                .font(.caption)
                                .foregroundStyle(ChatTheme.muted)
                            Text(createdToken)
                                .font(.caption.monospaced())
                                .foregroundStyle(ChatTheme.ink)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(ChatTheme.surface)

                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.setItems(
                                [[UTType.utf8PlainText.identifier: createdToken]],
                                options: [
                                    .localOnly: true,
                                    .expirationDate: Date().addingTimeInterval(120),
                                ]
                            )
                            #endif
                            copied = true
                        } label: {
                            Label(copied ? "Copied Token" : "Copy Token", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .foregroundStyle(ChatTheme.sidebarAccent)
                        }
                        .listRowBackground(ChatTheme.surface)
                    }
                } else {
                    Section {
                        TextField("Agent ID (e.g. research-bot)", text: $agentID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundStyle(ChatTheme.ink)
                            .listRowBackground(ChatTheme.surface)
                        TextField("Display name", text: $name)
                            .foregroundStyle(ChatTheme.ink)
                            .listRowBackground(ChatTheme.surface)
                        Toggle("Grant access to all MCP accounts", isOn: $grantAll)
                            .tint(ChatTheme.sidebarAccent)
                            .listRowBackground(ChatTheme.surface)
                    }

                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundStyle(ChatTheme.warning)
                                .listRowBackground(ChatTheme.surface)
                        }
                    }

                    Section {
                        Button {
                            Task { await create() }
                        } label: {
                            Text(busy ? "Creating…" : "Create Agent")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ChatTheme.background)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(ChatTheme.sidebarAccent)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(busy || !SignetConnectBlock.isValidIdentifier(agentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()))
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ChatTheme.background)
            .navigationTitle("New Signet Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(createdToken == nil ? "Cancel" : "Done") { dismiss() }
                }
            }
        }
    }

    private func create() async {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        let cleanID = agentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = cleanName.isEmpty ? cleanID : cleanName
        let requestedGrants = grantAll ? [SignetAgentGrant(integration: "*", instance: "*")] : []
        do {
            let created = try await SignetOwnerSigning.executeWithOwnerAuth(
                model: model,
                overview: overview,
                reason: "Create Agent Signet agent '\(resolvedName)'"
            ) { challengeID, sigHex in
                try await model.createSignetAgent(
                    id: cleanID,
                    name: resolvedName,
                    grants: requestedGrants,
                    ownerChallengeID: challengeID,
                    ownerSignatureHex: sigHex
                )
            }
            createdToken = created.token
            onCreated(created.agent)
        } catch SignetOwnerSigning.SigningError.cancelled {
            // Cancelled cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

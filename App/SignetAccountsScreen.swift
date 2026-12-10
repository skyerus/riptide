import RiptideCore
import SwiftUI

/// Native Settings view for inspecting and connecting external MCP accounts through Agent Signet OAuth2 PKCE.
struct SignetAccountsScreen: View {
    @Environment(WorkspaceState.self) private var workspace
    @State private var status: SignetOAuthStatus?
    @State private var loading = true
    @State private var connectingProviderID: String?
    @State private var errorMessage: String?
    @State private var lastConnectedMessage: String?

    private var activeModel: AgentChatModel? {
        for profile in workspace.orderedProfiles {
            if let model = workspace.agentChatModel(for: profile.id.uuidString) {
                return model
            }
        }
        return workspace.roster.first(where: { $0.target.id == "hermes" }) ?? workspace.roster.first
    }

    private var connectedProviders: [SignetOAuthProvider] {
        (status?.providers ?? []).filter(\.isConnected)
    }

    private var availableProviders: [SignetOAuthProvider] {
        (status?.providers ?? []).filter { !$0.isConnected }
    }

    var body: some View {
        List {
            if let lastConnectedMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(ChatTheme.sidebarAccent)
                        Text(lastConnectedMessage)
                            .font(.subheadline)
                            .foregroundStyle(ChatTheme.ink)
                    }
                    .listRowBackground(ChatTheme.sidebarAccent.opacity(0.12))
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(ChatTheme.warning)
                        .listRowBackground(ChatTheme.surface)
                }
            }

            if loading && status == nil {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading Agent Signet accounts…")
                            .foregroundStyle(ChatTheme.muted)
                    }
                    .listRowBackground(ChatTheme.surface)
                }
            } else if let status {
                if !connectedProviders.isEmpty {
                    Section {
                        ForEach(connectedProviders) { provider in
                            ForEach(provider.connectedInstances) { instance in
                                connectedRow(provider: provider, instance: instance)
                            }
                        }
                    } header: {
                        Text("Connected to Agent Signet")
                            .textCase(nil)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ChatTheme.muted)
                    }
                }

                Section {
                    ForEach(availableProviders) { provider in
                        availableProviderRow(provider)
                    }
                } header: {
                    Text("Add MCP Account")
                        .textCase(nil)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChatTheme.muted)
                } footer: {
                    Text("Sign in once via OAuth. Tokens are exchanged on your host and encrypted inside Agent Signet’s Vault—your agents call guarded MCP tools without ever seeing raw credentials.")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                }

                if status.providers.isEmpty {
                    Section {
                        Text("No OAuth providers available on this host.")
                            .foregroundStyle(ChatTheme.muted)
                            .listRowBackground(ChatTheme.surface)
                    }
                }
            } else {
                Section {
                    ContentUnavailableView(
                        "Agent Signet unavailable",
                        systemImage: "lock.shield",
                        description: Text("Connect a host running Agent Signet to onboard MCP accounts from iPhone.")
                    )
                    .listRowBackground(ChatTheme.surface)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(ChatTheme.background)
        .navigationTitle("Agent Signet")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("signet-accounts-screen")
        .refreshable {
            await loadStatus()
        }
        .task {
            await loadStatus()
        }
    }

    private func connectedRow(provider: SignetOAuthProvider, instance: SignetConnectedInstance) -> some View {
        HStack(spacing: 12) {
            Image(systemName: SignetConnectCard.symbolName(for: provider.id))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ChatTheme.sidebarAccent.opacity(0.14))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(provider.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.ink)
                Text(instance.upstreamID)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Circle()
                    .fill(ChatTheme.sidebarAccent)
                    .frame(width: 7, height: 7)
                Text("Connected")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ChatTheme.sidebarAccent)
            }
        }
        .padding(.vertical, 3)
        .listRowBackground(ChatTheme.surface)
        .accessibilityIdentifier("signet-connected-\(provider.id)")
    }

    private func availableProviderRow(_ provider: SignetOAuthProvider) -> some View {
        HStack(spacing: 12) {
            Image(systemName: SignetConnectCard.symbolName(for: provider.id))
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(provider.configured ? ChatTheme.ink : ChatTheme.muted)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ChatTheme.background.opacity(0.7))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(provider.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                Text(provider.configured ? provider.description : "Needs OAuth client ID on host")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            if connectingProviderID == provider.id {
                ProgressView()
                    .controlSize(.small)
            } else if provider.configured {
                Button("Connect") {
                    Task { await connect(provider) }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(ChatTheme.sidebarAccent)
                )
                .buttonStyle(.plain)
                .disabled(connectingProviderID != nil)
                .accessibilityIdentifier("signet-settings-connect-\(provider.id)")
            } else {
                Text("Host setup")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
            }
        }
        .padding(.vertical, 3)
        .listRowBackground(ChatTheme.surface)
    }

    private func loadStatus() async {
        guard let model = activeModel else {
            loading = false
            return
        }
        loading = true
        defer { loading = false }
        do {
            status = try await model.readSignetOAuthStatus()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func connect(_ provider: SignetOAuthProvider) async {
        guard let model = activeModel, connectingProviderID == nil else { return }
        connectingProviderID = provider.id
        errorMessage = nil
        defer { connectingProviderID = nil }
        do {
            let started = try await model.startSignetOAuth(
                integrationID: provider.id,
                instanceID: "personal"
            )
            let (state, code) = try await SignetOAuthSessionRunner.authorize(started)
            let done = try await model.completeSignetOAuth(state: state, code: code)
            lastConnectedMessage = "Connected \(provider.name) (\(done.upstreamID)) in Agent Signet Vault."
            status = try await model.readSignetOAuthStatus()
        } catch SignetOAuthError.cancelled {
            // User cancelled cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

import RiptideCore
import SwiftUI

/// Inline Agent Signet MCP OAuth onboarding card rendered for structured ```` ```signet-connect ```` blocks.
/// Provider status, scopes, and authorize URLs are always fetched out-of-band from the host's Agent Signet Hub.
struct SignetConnectCard: View {
    let block: SignetConnectBlock
    let model: AgentChatModel
    var onConnected: ((SignetOAuthCompletion) -> Void)? = nil

    @State private var status: SignetOAuthStatus?
    @State private var overview: SignetOverview?
    @State private var completion: SignetOAuthCompletion?
    @State private var loadingStatus = true
    @State private var authorizing = false
    @State private var showingSetupSheet = false
    @State private var errorMessage: String?

    private var catalogItem: SignetCatalogItem {
        if let found = overview?.catalogItem(id: block.integrationID) {
            return found
        }
        return SignetCatalogItem(
            id: block.integrationID,
            name: displayName,
            description: block.reason ?? "",
            supportsOAuth: provider != nil,
            oauthConfigured: provider?.configured ?? false,
            availableClients: provider?.availableClients ?? [],
            defaultScopes: provider?.defaultScopes ?? "",
            supportsToken: true,
            tokenLabel: block.integrationID == "github" ? "Personal Access Token" : "API Key",
            authType: provider != nil ? "oauth2" : "api_key"
        )
    }

    private var provider: SignetOAuthProvider? {
        status?.provider(id: block.integrationID)
    }

    private var connectedInstance: SignetConnectedInstance? {
        status?.connectedInstance(integrationID: block.integrationID, instanceID: block.instanceID)
    }

    private var isConnected: Bool {
        completion != nil || connectedInstance != nil
    }

    private var displayName: String {
        provider?.name ?? Self.fallbackDisplayName(for: block.integrationID)
    }

    private var scopeSummary: String {
        let raw = (block.scopes?.isEmpty == false ? block.scopes : provider?.defaultScopes) ?? ""
        return Self.compactScopes(raw)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            headerRow

            if let reason = block.reason, !reason.isEmpty {
                Text(reason)
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.ink.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !scopeSummary.isEmpty && !isConnected {
                Text(scopeSummary)
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(2)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .accessibilityIdentifier("signet-connect-error")
            }

            actionArea
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ChatTheme.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(
                    isConnected ? ChatTheme.sidebarAccent.opacity(0.32) : ChatTheme.border,
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("signet-connect-card-\(block.integrationID)")
        .task(id: block.id) {
            await loadStatus()
        }
        .sheet(isPresented: $showingSetupSheet) {
            SignetIntegrationSetupSheet(
                item: catalogItem,
                model: model,
                initialInstanceID: block.instanceID,
                initialScopes: block.scopes,
                redirectURI: overview?.redirectURI ?? SignetOAuthStart.defaultRedirectURI
            ) { done in
                completion = done
                Task { await loadStatus() }
                onConnected?(done)
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 9) {
            Image(systemName: Self.symbolName(for: block.integrationID))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .accessibilityHidden(true)

            Text("Connect \(displayName)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ChatTheme.ink)
                .lineLimit(1)

            Spacer(minLength: 8)
        }
    }

    @ViewBuilder
    private var actionArea: some View {
        if isConnected {
            let upstream = completion?.upstreamID ?? connectedInstance?.upstreamID ?? block.id
            HStack(spacing: 8) {
                RiptideIcon(glyph: .check, size: 13, weight: 1.8)
                    .foregroundStyle(ChatTheme.sidebarAccent)
                Text("Connected")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ChatTheme.ink)
                Text("· \(upstream)")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("signet-connect-connected-\(block.integrationID)")
        } else if loadingStatus {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(ChatTheme.sidebarAccent)
                Text("Checking Agent Signet…")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
            }
            .padding(.vertical, 6)
        } else if provider?.configured == false {
            Button {
                showingSetupSheet = true
            } label: {
                Text("Set up \(displayName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChatTheme.background)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .background(ChatTheme.sidebarAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("signet-connect-setup-\(block.integrationID)")
        } else {
            Button {
                Task { await connect() }
            } label: {
                HStack(spacing: 8) {
                    if authorizing {
                        ProgressView()
                            .tint(ChatTheme.background)
                            .controlSize(.small)
                    }
                    Text(authorizing ? "Connecting…" : "Sign in with \(displayName)")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(ChatTheme.background)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(ChatTheme.sidebarAccent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(authorizing)
            .accessibilityIdentifier("signet-connect-button-\(block.integrationID)")
        }
    }

    private func loadStatus() async {
        loadingStatus = true
        defer { loadingStatus = false }
        do {
            status = try await model.readSignetOAuthStatus()
            overview = try? await model.readSignetOverview()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func connect() async {
        guard !authorizing else { return }
        authorizing = true
        errorMessage = nil
        defer { authorizing = false }
        do {
            let started = try await model.startSignetOAuth(
                integrationID: block.integrationID,
                instanceID: block.instanceID,
                label: block.label,
                scopes: block.scopes
            )
            let (state, code) = try await SignetOAuthSessionRunner.authorize(started)
            let done = try await model.completeSignetOAuth(state: state, code: code)
            completion = done
            status = try? await model.readSignetOAuthStatus()
            onConnected?(done)
        } catch SignetOAuthError.cancelled {
            // User dismissed the system sign-in sheet cleanly.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    static func symbolName(for integrationID: String) -> String {
        switch integrationID.lowercased() {
        case "github": "chevron.left.forwardslash.chevron.right"
        case "google-workspace", "google-drive": "folder.badge.person.crop"
        case "google-gmail": "envelope.badge.shield.half.filled"
        case "google-calendar": "calendar"
        case "google-colab": "cpu"
        case "google-veo": "film"
        case "slack": "number.square"
        case "linear": "checklist"
        case "freeagent": "sterlingsign.circle"
        case "elevenlabs": "waveform"
        case "netlify": "globe"
        case "supabase": "cylinder.split.1x2"
        case "sentry": "exclamationmark.shield"
        case "porkbun": "network"
        default: "key.shield"
        }
    }

    static func fallbackDisplayName(for integrationID: String) -> String {
        switch integrationID.lowercased() {
        case "github": "GitHub"
        case "google-workspace": "Google Workspace"
        case "google-gmail": "Gmail"
        case "google-drive": "Google Drive"
        case "google-calendar": "Google Calendar"
        case "google-colab": "Google Colab"
        case "slack": "Slack"
        case "linear": "Linear"
        case "freeagent": "FreeAgent"
        default: integrationID.capitalized
        }
    }

    static func compactScopes(_ raw: String) -> String {
        let parts = raw
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map { token -> String in
                let s = String(token)
                if let last = s.split(separator: "/").last, s.hasPrefix("https://") {
                    return String(last)
                }
                return s
            }
        if parts.isEmpty { return "" }
        if parts.count <= 4 { return parts.joined(separator: " · ") }
        return parts.prefix(3).joined(separator: " · ") + " +\(parts.count - 3)"
    }
}

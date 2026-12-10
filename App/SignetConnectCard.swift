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
        VStack(alignment: .leading, spacing: 14) {
            headerRow

            if let reason = block.reason, !reason.isEmpty {
                Text(reason)
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.ink.opacity(0.88))
                    .fixedSize(horizontal: false, vertical: true)
            }

            metadataRows

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(ChatTheme.warning)
                    .accessibilityIdentifier("signet-connect-error")
            }

            actionArea
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(ChatTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(
                    isConnected ? ChatTheme.sidebarAccent.opacity(0.42) : ChatTheme.border,
                    lineWidth: 1
                )
        )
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
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(ChatTheme.sidebarAccent.opacity(0.14))
                    .frame(width: 40, height: 40)
                Image(systemName: Self.symbolName(for: block.integrationID))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(ChatTheme.sidebarAccent)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Connect \(displayName)")
                    .font(.headline)
                    .foregroundStyle(ChatTheme.ink)
                    .lineLimit(1)
                Text("Sign in once · Signet MCP")
                    .font(.caption)
                    .foregroundStyle(ChatTheme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }

            Spacer(minLength: 8)

            Text("Signet Vault")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ChatTheme.sidebarAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(ChatTheme.sidebarAccent.opacity(0.12))
                )
        }
    }

    private var metadataRows: some View {
        VStack(alignment: .leading, spacing: 7) {
            infoRow(label: "MCP route", value: "\(block.integrationID)/\(block.instanceID)")
            if !scopeSummary.isEmpty {
                infoRow(label: "Access", value: scopeSummary)
            }
            infoRow(label: "Credentials", value: "Encrypted on host · Never sent to model")
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(ChatTheme.background.opacity(0.65))
        )
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(ChatTheme.muted)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(.caption.weight(.medium))
                .foregroundStyle(ChatTheme.ink.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var actionArea: some View {
        if isConnected {
            let upstream = completion?.upstreamID ?? connectedInstance?.upstreamID ?? block.id
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(ChatTheme.sidebarAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connected")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChatTheme.ink)
                        .lineLimit(1)
                    Text("\(upstream) · Signet Vault")
                        .font(.caption)
                        .foregroundStyle(ChatTheme.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 6)
                Text("Active in MCP")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ChatTheme.sidebarAccent)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(ChatTheme.sidebarAccent.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ChatTheme.sidebarAccent.opacity(0.32), lineWidth: 1)
            )
            .accessibilityIdentifier("signet-connect-connected-\(block.integrationID)")
        } else if loadingStatus {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking Agent Signet…")
                    .font(.subheadline)
                    .foregroundStyle(ChatTheme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
        } else if provider?.configured == false {
            Button {
                showingSetupSheet = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.subheadline.weight(.semibold))
                    Text("Set up & Sign in with \(displayName)")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(ChatTheme.sidebarAccent)
                )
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
                            .tint(.black)
                            .controlSize(.small)
                    } else {
                        Image(systemName: "lock.shield.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(authorizing ? "Connecting to Agent Signet…" : "Sign in with \(displayName)")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(ChatTheme.sidebarAccent)
                )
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
